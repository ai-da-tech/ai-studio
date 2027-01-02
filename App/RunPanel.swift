import Debugging
import AppKit
import Running
import StudioArt
import SwiftUI

/// The top bar's run controls, as icons: Run, Stop, and a menu of what to run — the chosen one ticked, and
/// named in the tooltip.
struct RunControls: View {
    let runs: ProjectRuns

    var body: some View {
        ControlGroupBox(spacing: 0) {
            Button {
                if let chosen = toolbarConfiguration { runs.run(chosen) }
            } label: {
                Image(systemName: isChosenRunning ? "arrow.clockwise" : "play.fill")
                    .foregroundStyle(toolbarConfiguration == nil ? Color.secondary : StudioColor.success)
                    .toolbarIcon()
            }
            .disabled(toolbarConfiguration == nil)
            .keyboardShortcut("r")
            .help(toolbarConfiguration.map { isChosenRunning ? Text("Restart “\($0.title)” (⌘R)") : Text("Run “\($0.title)” (⌘R)") } ?? Text("Run (⌘R)"))
            .accessibilityLabel(isChosenRunning ? Text("Restart") : Text("Run"))
            Button {
                toolbarSession?.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(isChosenRunning ? StudioColor.failure : Color.secondary)
                    .toolbarIcon()
            }
            .disabled(!isChosenRunning)
            .keyboardShortcut(".")
            .help("Stop (⌘.)")
            .accessibilityLabel("Stop")
            Menu {
                if runs.shownConfigurations.isEmpty {
                    Text(runs.isLoading ? "Looking for configurations…" : "Nothing to run was found")
                }
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.items) { configuration in
                            Button {
                                runs.run(configuration)
                            } label: {
                                if configuration.id == toolbarConfiguration?.id { Image(systemName: "checkmark") }
                                Text(verbatim: configuration.name)
                                Text(verbatim: configuration.command)
                            }
                        }
                    }
                }
                Divider()
                Section("Containers") {
                    ForEach(runs.containerRuns, id: \.label) { run in
                        Button("Edit “\(run.label)”…") { runs.editingContainer = (run, run.label) }
                    }
                    Button("New Container Configuration…") { runs.editingContainer = (ContainerRun(label: ""), nil) }
                        .disabled(runs.tasksFolder == nil)
                }
            } label: {
                if runs.isLoading {
                    ProgressView().controlSize(.mini).toolbarIcon()
                } else {
                    Label("Choose what to run", systemImage: symbol(toolbarConfiguration?.source)).labelStyle(.iconOnly).toolbarIcon()
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .help(toolbarConfiguration.map { Text("Choose what to run — now “\($0.title)”") } ?? Text("Choose what to run"))
            .accessibilityLabel("Choose what to run")
        }
        #if DEBUG
        // `-StudioEditContainer YES` opens a new container configuration, for screenshots.
        .task {
            guard UserDefaults.standard.bool(forKey: "StudioEditContainer") else { return }
            try? await Task.sleep(for: .seconds(3))
            var run = ContainerRun(label: "crypto-api")
            run.dockerfile = "${workspaceFolder}/src/Domains/SerialDomain/Services/Crypto.API/Dockerfile"
            run.context = "${workspaceFolder}"
            run.image = "crypto-api"
            run.platform = "linux/amd64"
            run.containerName = "crypto-api"
            run.ports = [.init(host: 8080, container: 8080), .init(host: 8081, container: 8081)]
            run.dockerHost = ContainerRunSheet.ownEngine
            runs.editingContainer = (run, nil)
        }
        #endif
        .sheet(isPresented: Binding(get: { runs.editingContainer != nil }, set: { if !$0 { runs.editingContainer = nil } })) {
            if let editing = runs.editingContainer { ContainerRunSheet(runs: runs, original: editing.run, oldLabel: editing.label) }
        }
    }

    private var toolbarSession: RunSession? {
        if runs.shownSessionID != nil { return runs.shownSession }
        return runs.chosen.flatMap(runs.session(for:))
    }

    private var toolbarConfiguration: RunConfiguration? {
        if let session = toolbarSession {
            return runs.configurations.first { $0.id == session.configuration.id }
        }
        return runs.chosen
    }

    private var isChosenRunning: Bool {
        toolbarSession?.state == .running
    }

    private struct Group {
        let title: String
        let items: [RunConfiguration]
    }

    /// Configurations by where they come from: each file's folder, VS Code's tasks first.
    private var groups: [Group] {
        var order: [String] = []
        var items: [String: [RunConfiguration]] = [:]
        for configuration in runs.shownConfigurations {
            let title = configuration.place.isEmpty || configuration.source == .vscode
                ? configuration.source.title
                : "\(configuration.source.title) · \(configuration.place)"
            if items[title] == nil { order.append(title) }
            items[title, default: []].append(configuration)
        }
        return order.map { Group(title: $0, items: items[$0] ?? []) }
    }
}

func symbol(_ source: RunConfiguration.Source?) -> String {
    switch source {
    case .vscode: "curlybraces.square"
    case .compose: "shippingbox.and.arrow.backward"
    case .make: "hammer"
    case .shell: "terminal"
    case .npm: "shippingbox"
    case .go, .cargo, .dotnet, .swift, .python, .dart, .flutter, .java, .kotlin: "chevron.left.forwardslash.chevron.right"
    case nil: "play"
    }
}

/// The runs' output under the open task or file: a tab per run, its output as a terminal would show it.
struct RunPanel: View {
    @State private var showHistory = false
    let runs: ProjectRuns
    let debugger: ProjectDebugger

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("Panel", selection: Binding(get: { runs.panelTab }, set: { runs.panelTab = $0 })) {
                    Text("Runs").tag(ProjectRuns.PanelTab.run)
                    Text("Debug").tag(ProjectRuns.PanelTab.debug)
                    Text("Terminal").tag(ProjectRuns.PanelTab.terminal)
                }
                .adaptiveSegmentedPicker()
                .controlSize(.small)
                .padding(.horizontal, 8)
                if runs.panelTab == .debug {
                    Spacer()
                } else if runs.panelTab == .terminal {
                    TerminalControls(list: runs.terminals, profiles: runs.terminalProfiles)
                } else {
                    ScrollViewReader { reader in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                ForEach(runs.sessions) { session in
                                    tab(session)
                                }
                            }
                        }
                        .onChange(of: runs.shownSession?.id, initial: true) { _, id in
                            if let id { reader.scrollTo(id) }
                        }
                    }
                    Spacer(minLength: 8)
                }
                if runs.panelTab == .run {
                    Button { showHistory = true } label: { Label("Run history", systemImage: "clock.arrow.circlepath") }
                        .labelStyle(.iconOnly).help("Run history")
                        .popover(isPresented: $showHistory) { RunHistoryList(runs: runs) }
                }
                if runs.panelTab == .run, let session = runs.shownSession {
                    if session.ready, let port = session.configuration.readyPorts.first, let url = URL(string: "http://localhost:\(port)") {
                        Link(destination: url) { Text(verbatim: "localhost:\(port)").font(.caption) }
                            .help("Open in the browser")
                            .padding(.trailing, 10)
                    }
                    Button { session.clear() } label: { Image(systemName: "trash") }
                        .help("Clear the output")
                        .accessibilityLabel("Clear the output")
                    Button { runs.run(session.configuration) } label: { Image(systemName: "arrow.clockwise") }
                        .help("Run again")
                        .accessibilityLabel("Run again")
                        .padding(.leading, 10)
                    Button { session.stop() } label: { Image(systemName: "stop.fill") }
                        .disabled(session.state != .running)
                        .help("Stop")
                        .accessibilityLabel("Stop")
                        .padding(.leading, 10)
                }
                Button {
                    withAnimation(.snappy) { runs.isMaximized.toggle() }
                } label: {
                    Image(systemName: runs.isMaximized ? "chevron.down.2" : "chevron.up.2")
                }
                .help(runs.isMaximized ? "Restore the panel's size" : "Maximize the panel")
                .accessibilityLabel(runs.isMaximized ? "Restore the panel's size" : "Maximize the panel")
                .padding(.leading, 12)
                Button {
                    withAnimation(.snappy) { runs.showsPanel = false }
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Hide the panel")
                .accessibilityLabel("Hide the panel")
                .padding(.horizontal, 12)
            }
            .buttonStyle(.borderless)
            .frame(height: 30)
            .studioGlassBar()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if runs.panelTab == .debug {
                DebugPanel(debugger: debugger)
            } else if runs.panelTab == .terminal {
                if !runs.terminals.sessions.isEmpty {
                    TerminalArea(list: runs.terminals)
                } else {
                    Button("Open a Terminal") { runs.openTerminal() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let session = runs.shownSession {
                RunOutput(session: session)
            } else {
                note("Choose what to run in the bar above.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.quaternary.opacity(0.15))
        .onChange(of: runs.panelTab) {
            if runs.panelTab == .terminal, runs.terminals.sessions.isEmpty { runs.openTerminal() }
        }
    }

    private func tab(_ session: RunSession) -> some View {
        let shown = runs.shownSession?.id == session.id
        return HStack(spacing: 6) {
            Circle()
                .fill(color(session))
                .frame(width: 7, height: 7)
                .help(status(session))
            Text(verbatim: session.configuration.title)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityAddTraits(shown ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { runs.shownSessionID = session.id }
            Button { runs.close(session) } label: {
                Image(systemName: "xmark").font(.caption2)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(session.state == .running ? "Stop and close" : "Close")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(shown ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear))
        .overlay(alignment: .bottom) {
            if shown { Rectangle().fill(StudioColor.accent).frame(height: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture { runs.shownSessionID = session.id }
        .help(Text(verbatim: session.configuration.title + "\n" + session.configuration.command))
    }

    /// Running but not serving its ports yet: waiting; serving them, or with none to wait for: running.
    private func status(_ session: RunSession) -> Text {
        guard session.state == .running, !session.configuration.readyPorts.isEmpty else { return Text(verbatim: "") }
        let ports = session.configuration.readyPorts.map { "localhost:\($0)" }.joined(separator: ", ")
        return session.ready ? Text("Ready · \(ports)") : Text("Starting — waiting for \(ports)")
    }

    private func color(_ session: RunSession) -> Color {
        switch session.state {
        case .running: !session.configuration.readyPorts.isEmpty && !session.ready ? StudioColor.waiting : StudioColor.success
        case .exited(0): .secondary
        case .exited, .failed: StudioColor.failure
        case .stopped: .secondary
        }
    }
}

/// A run's output in a text view that keeps to the end while it grows, unless the user scrolled up.
struct RunOutput: NSViewRepresentable {
    let sessionID: UUID
    let resets: Int
    let output: String

    init(session: RunSession) {
        sessionID = session.id
        resets = session.resets
        output = session.output
    }

    init(debug: DebugRun) {
        sessionID = debug.id
        resets = debug.console.resets
        output = debug.console.text
    }

    final class Coordinator {
        var sessionID: UUID?
        var resets = -1
        var shown = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 8, height: 6)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage else { return }
        let coordinator = context.coordinator
        let switched = coordinator.sessionID != sessionID
        let reset = switched || coordinator.resets != resets || output.utf8.count < coordinator.shown
        guard reset || output.utf8.count != coordinator.shown else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]
        let atEnd = scroll.documentVisibleRect.maxY >= text.bounds.height - 24
        if reset {
            storage.setAttributedString(NSAttributedString(string: output, attributes: attributes))
            coordinator.sessionID = sessionID
            coordinator.resets = resets
        } else if output.utf8.count > coordinator.shown {
            let start = output.utf8.index(output.utf8.startIndex, offsetBy: coordinator.shown)
            storage.append(NSAttributedString(string: String(output[start...]), attributes: attributes))
        }
        coordinator.shown = output.utf8.count
        if switched || atEnd { text.scrollToEndOfDocument(nil) }
    }
}

/// A few icon buttons in one rounded box, evenly spaced, as the top bar's groups are.
struct ControlGroupBox<Content: View>: View {
    @Environment(\.insideStudioGlassBar) private var insideBar
    /// 10 between loose controls; 0 between icons that are `toolbarIcon()`s, which carry their own room.
    var spacing: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: spacing) {
            content()
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, spacing < 10 ? 3 : 9)
        .frame(height: 24)
        .background(.quaternary.opacity(insideBar ? 0 : 0.35), in: Capsule())
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// A toolbar button's icon: one size and a square hit area for all of them, whatever the symbol's own shape.
    func toolbarIcon() -> some View {
        self.font(.callout)
            .imageScale(.medium)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }
}

private struct RunHistoryList: View {
    @State private var filter = RunHistory.Filter.all
    @State private var query = ""
    let runs: ProjectRuns
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("Run history").font(.headline)
            if runs.history.items.isEmpty { Text("No runs yet").foregroundStyle(.secondary) }
            HStack {
                TextField("Filter runs", text: $query)
                Picker("Run history", selection: $filter) {
                    Text("All runs").tag(RunHistory.Filter.all)
                    Text("Failed or interrupted").tag(RunHistory.Filter.failures)
                    Text("Passed after failure").tag(RunHistory.Filter.recovered)
                }.labelsHidden().frame(width: 200)
            }
            List(runs.history.matching(filter, query: query)) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: item.title).lineLimit(1)
                        Text(item.started, format: .dateTime.day().month().hour().minute().second())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    switch item.result {
                    case .running: Text("Running")
                    case .interrupted: Text("Interrupted")
                    case .failed: Text("Failed").foregroundStyle(.red)
                    case .stopped: Text("Stopped")
                    case .exited(0):
                        Text(runs.history.recoveredAfterFailure(item) ? "Passed after failure" : "Succeeded").foregroundStyle(.green)
                    case .exited(let code):
                        Text("Exit code: \(Int(code))").foregroundStyle(.red)
                    }
                    if let configuration = runs.configurations.first(where: { $0.id == item.configuration }) {
                        Button {
                            dismiss()
                            runs.run(configuration)
                        } label: { Label("Run again", systemImage: "play.fill") }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                        .disabled(runs.session(for: configuration)?.state == .running)
                    }
                }
            }
        }.padding().frame(width: 470, height: 340)
    }
}
