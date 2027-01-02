import AppKit
import Debugging
import StudioArt
import SwiftUI

/// The top bar's debug controls: the `launch.json` configuration or compound to debug, and Debug.
struct DebugControls: View {
    let debugger: ProjectDebugger
    let runs: ProjectRuns

    var body: some View {
        if let run = debugger.shownSession, run.isFlutterApp, run.isLive {
            ControlGroupBox(spacing: 4) {
                Button { run.hotReload() } label: { Image(systemName: "bolt.fill").toolbarIcon() }.help("Hot Reload (⌥⌘R)")
                Button { run.hotRestart() } label: { Image(systemName: "arrow.counterclockwise").toolbarIcon() }.help("Hot Restart (⇧⌥⌘R)")
                switch run.flutterUpdate {
                case .pending: ProgressView().controlSize(.small)
                case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success).help("Flutter update succeeded")
                case .failed(let reason): Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(Text(verbatim: reason))
                case nil: EmptyView()
                }
            }
        }
        if debugger.hasConfigurations {
            ControlGroupBox(spacing: 0) {
                Button {
                    if let chosen = debugger.chosen { start(chosen) }
                } label: {
                    Image(systemName: "ladybug.fill")
                        .foregroundStyle(debugger.isActive ? StudioColor.waiting : StudioColor.success)
                        .toolbarIcon()
                        .overlay(alignment: .topTrailing) {
                            // Something is being debugged: a pulsing dot, seen with the panel closed too.
                            if debugger.isActive {
                                SessionDot(color: StudioColor.success, pulses: true)
                                    .scaleEffect(0.8)
                                    .offset(x: 4, y: -3)
                            }
                        }
                }
                .disabled(debugger.chosen == nil)
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .help(debugger.chosen.map { Text("Debug “\($0)” (⇧⌘D)") } ?? Text("Debug (⇧⌘D)"))
                .accessibilityLabel("Debug")
                Menu {
                    if !debugger.shownCompounds.isEmpty {
                        Section("Compounds") {
                            ForEach(debugger.shownCompounds) { compound in
                                Button { start(compound.name) } label: {
                                    if compound.name == debugger.chosen { Image(systemName: "checkmark") }
                                    Text(verbatim: compound.name)
                                    Text(verbatim: compound.configurations.joined(separator: ", "))
                                }
                            }
                        }
                    }
                    if !debugger.shownLaunchConfigurations.isEmpty {
                        Section("launch.json") {
                            ForEach(debugger.shownLaunchConfigurations) { configuration in
                                configurationButton(configuration)
                            }
                        }
                    }
                    let detected = debugger.shownConfigurations.filter { configuration in !debugger.launchConfigurations.contains { $0.name == configuration.name } }
                    if !detected.isEmpty {
                        Section("Found in the Project") {
                            ForEach(detected) { configuration in
                                configurationButton(configuration)
                            }
                        }
                    }
                    Divider()
                    Toggle("Verbose Output", isOn: Binding(get: { debugger.verbose }, set: { debugger.verbose = $0 }))
                    if !debugger.breakpoints.isEmpty {
                        Button("Remove All Breakpoints", systemImage: "circle.slash") { debugger.clearBreakpoints() }
                    }
                } label: {
                    Label("Choose what to debug", systemImage: "list.bullet").labelStyle(.iconOnly).toolbarIcon()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .help(debugger.chosen.map { Text("Choose what to debug — now “\($0)”") } ?? Text("Choose what to debug"))
                .accessibilityLabel("Choose what to debug")
            }
        }
    }

    private func configurationButton(_ configuration: DebugConfiguration) -> some View {
        Button { start(configuration.name) } label: {
            if configuration.name == debugger.chosen { Image(systemName: "checkmark") }
            Text(verbatim: configuration.name)
            Text(verbatim: "\(configuration.type) · \(configuration.request)")
        }
    }

    private func start(_ name: String) {
        runs.panelTab = .debug
        runs.showsPanel = true
        debugger.start(name, runs: runs)
    }
}

/// A debug session: stepping controls, the stack, the variables and the console.
struct DebugPanel: View {
    let debugger: ProjectDebugger

    var body: some View {
        if let run = debugger.shownSession {
            GeometryReader { area in
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        DebugToolbar(debugger: debugger, run: run)
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        HStack(spacing: 0) {
                            FramesList(run: run)
                                .frame(width: 250)
                            Rectangle().fill(StudioColor.hairline).frame(width: 1)
                            VariablesList(debugger: debugger, run: run)
                                .frame(minWidth: 220)
                            Rectangle().fill(StudioColor.hairline).frame(width: 1)
                            DebugConsole(run: run)
                                .frame(minWidth: 240)
                        }
                    }
                    .frame(width: max(area.size.width, 250 + 220 + 240 + 2), height: area.size.height)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "ladybug").font(.title2).foregroundStyle(.tertiary)
                note(debugger.hasConfigurations
                     ? "Choose a configuration next to the ladybug in the bar above. Click a line number to set a breakpoint; right-click it for a condition or a log message."
                     : "Debug configurations come from .vscode/launch.json. Click a line number to set a breakpoint; right-click it for a condition or a log message.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A session's dot, with a ring pulsing out while it starts, runs or stops — as a working task's.
private struct SessionDot: View {
    let color: Color
    let pulses: Bool

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .background {
                if pulses {
                    PulseRing(color: color)
                }
            }
    }
}

private struct DebugToolbar: View {
    let debugger: ProjectDebugger
    let run: DebugRun

    var body: some View {
        HStack(spacing: 9) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(debugger.sessions) { session in
                            HStack(spacing: 6) {
                                SessionDot(color: color(session.state), pulses: session.state == .starting || session.state == .running || session.isStopping)
                                Text(verbatim: session.name).font(.caption).lineLimit(1)
                                    .frame(maxWidth: 180).truncationMode(.middle).help(Text(verbatim: session.name))
                                    .accessibilityAddTraits(session.id == run.id ? [.isButton, .isSelected] : .isButton)
                                    .accessibilityAction { debugger.show(session) }
                                Button { debugger.close(session) } label: {
                                    Image(systemName: "xmark").font(.caption2).frame(width: 24, height: 24).contentShape(Rectangle())
                                }
                                    .buttonStyle(.borderless)
                                    .help("Stop and close")
                                    .accessibilityLabel("Close")
                            }
                            .padding(.vertical, 2)
                            .padding(.horizontal, 8)
                            .background(session.id == run.id ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                            .onTapGesture { debugger.show(session) }
                        }
                    }
                }
                .onChange(of: run.id, initial: true) { reader.scrollTo(run.id) }
            }
            if run.state == .starting || run.isStopping { ProgressView().controlSize(.mini) }
            Text(verbatim: stateText).font(.caption).foregroundStyle(stateStyle).lineLimit(1)
                .help(Text(verbatim: stateText))
            if run.canReconnect, run.isLive {
                Toggle(isOn: Binding(get: { run.reconnectOnLoss }, set: { run.reconnectOnLoss = $0 })) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .help("Reconnect to the sandbox debugger after a lost connection, up to 8 attempts per session")
                .accessibilityLabel("Reconnect on connection loss")
            }
            Toggle(isOn: Binding(get: { debugger.verbose }, set: { debugger.verbose = $0 })) {
                Image(systemName: "text.magnifyingglass")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help(debugger.verbose
                  ? "Verbose output is on: Flutter runs with --verbose and every debugger event shows in the console. Applies from the next start"
                  : "Verbose output: Flutter runs with --verbose and every debugger event shows in the console. Applies from the next start")
            .accessibilityLabel("Verbose Output")
            if !run.exceptionFilters.isEmpty {
                Menu {
                    ForEach(run.exceptionFilters) { filter in
                        Toggle(isOn: Binding(get: { run.enabledExceptions.contains(filter.filter) }, set: { run.setException(filter.filter, on: $0) })) {
                            Text(verbatim: filter.label)
                        }
                        .help(Text(verbatim: filter.description ?? filter.label))
                    }
                } label: {
                    Image(systemName: run.enabledExceptions.isEmpty ? "exclamationmark.triangle" : "exclamationmark.triangle.fill")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Stop on exceptions")
                .accessibilityLabel("Stop on exceptions")
            }
            Group {
                if run.isStopped {
                    control("play.fill", "Resume (F9)", key: KeyEquivalent(Character(UnicodeScalar(NSF9FunctionKey)!)), modifiers: []) { run.step(.continue) }
                } else {
                    control("pause.fill", "Pause", key: nil) { run.step(.pause) }
                        .disabled(run.state != .running)
                }
                control("arrow.turn.down.right", "Step Over (F8)", key: KeyEquivalent(Character(UnicodeScalar(NSF8FunctionKey)!)), modifiers: []) { run.step(.next) }
                    .disabled(!run.isStopped)
                control("arrow.down.to.line", "Step Into (F7)", key: KeyEquivalent(Character(UnicodeScalar(NSF7FunctionKey)!)), modifiers: []) { run.step(.stepIn) }
                    .disabled(!run.isStopped)
                control("arrow.up.to.line", "Step Out (⇧F8)", key: KeyEquivalent(Character(UnicodeScalar(NSF8FunctionKey)!)), modifiers: [.shift]) { run.step(.stepOut) }
                    .disabled(!run.isStopped)
                if run.isFlutterApp {
                    Divider().frame(height: 14)
                    control("bolt.fill", "Hot Reload (⌥⌘R)", key: "r", modifiers: [.command, .option]) { run.hotReload() }
                        .foregroundStyle(StudioColor.waiting)
                    control("arrow.counterclockwise", "Hot Restart (⇧⌥⌘R)", key: "r", modifiers: [.command, .option, .shift]) { run.hotRestart() }
                }
                if run.isFlutterApp || run.vmServiceURI != nil, run.isLocal, run.isLive {
                    // Flutter's DevTools by name, its pages one click away; ready once the VM service is known.
                    Menu {
                        ForEach(DebugRun.DevToolsPage.allCases) { page in
                            Button { run.openDevTools(page) } label: { Label(page.title, systemImage: page.symbol) }
                        }
                    } label: {
                        Label("DevTools", systemImage: "wrench.and.screwdriver")
                            .labelStyle(.iconOnly)
                    } primaryAction: {
                        run.openDevTools()
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(run.vmServiceURI == nil)
                    .help(run.vmServiceURI == nil ? "DevTools are ready once the app has started" : "Open DevTools: the Widget Inspector, or another page from the menu")
                }
                control("arrow.clockwise", "Restart (⇧⌘F5)", key: KeyEquivalent(Character(UnicodeScalar(NSF5FunctionKey)!)), modifiers: [.command, .shift]) { debugger.restart(run) }
                    .disabled(run.configuration == nil)
                control("stop.fill", "Stop (⌘F2)", key: KeyEquivalent(Character(UnicodeScalar(NSF2FunctionKey)!)), modifiers: [.command]) { run.stop() }
                    .disabled(!run.isLive || run.isStopping)
                    .foregroundStyle(run.isLive && !run.isStopping ? StudioColor.failure : Color.secondary)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .studioGlassBar()
    }

    private var stateText: String {
        if run.isStopping { return String(localized: "Stopping…") }
        return switch run.state {
        case .starting: run.progress ?? String(localized: "Starting…")
        case .running: run.progress ?? String(localized: "Running")
        case .stopped(let reason): reason.isEmpty ? String(localized: "Paused") : String(localized: "Paused: \(reason)")
        case .ended: String(localized: "Ended")
        case .failed(let message): message.count < 60 && !message.contains("\n") ? message : String(localized: "Failed")
        }
    }

    /// Green while it starts, red when it failed or exited with an error.
    private var stateStyle: AnyShapeStyle {
        switch run.state {
        case .starting: AnyShapeStyle(StudioColor.success)
        case .failed: AnyShapeStyle(StudioColor.failure)
        default: AnyShapeStyle(.secondary)
        }
    }

    private func control(_ symbol: String, _ help: LocalizedStringKey, key: KeyEquivalent?, modifiers: EventModifiers = [], action: @escaping () -> Void) -> some View {
        let button = Button(action: action) { Image(systemName: symbol) }
            .help(help)
            .accessibilityLabel(help)
        return Group {
            if let key { button.keyboardShortcut(key, modifiers: modifiers) } else { button }
        }
    }

    private func color(_ state: DebugRun.State) -> Color {
        switch state {
        case .starting, .running: StudioColor.success
        case .stopped: StudioColor.waiting
        case .ended: .secondary
        case .failed: StudioColor.failure
        }
    }
}

private struct FramesList: View {
    let run: DebugRun

    var body: some View {
        List {
            if run.threads.count > 1 {
                Section("Threads") {
                    ForEach(run.threads) { thread in
                        Text(verbatim: thread.name.isEmpty ? "#\(thread.id)" : thread.name)
                            .font(.caption)
                            .foregroundStyle(thread.id == run.stoppedThread ? StudioColor.accent : .primary)
                            .contentShape(Rectangle())
                            .onTapGesture { Task { await run.select(thread: thread.id) } }
                    }
                }
            }
            Section("Call Stack") {
                if run.frames.isEmpty {
                    Text(run.isLive ? "Running — the stack shows when it pauses." : "No stack.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(run.frames) { frame in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: frame.name)
                            .font(.code(-2))
                            .lineLimit(1)
                        if let path = frame.path {
                            Text(verbatim: "\((path as NSString).lastPathComponent):\(frame.line)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .opacity(frame.path == nil ? 0.55 : 1)
                    .padding(.vertical, 1)
                    .listRowBackground(frame.id == run.selectedFrame?.id ? StudioColor.accent.opacity(0.18) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await run.select(frame) } }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }
}

private struct VariablesList: View {
    let debugger: ProjectDebugger
    let run: DebugRun
    @State private var newWatch = ""

    var body: some View {
        List {
            Section("Watch") {
                ForEach(debugger.watches, id: \.self) { expression in
                    HStack(spacing: 6) {
                        Text(verbatim: expression)
                            .font(.code(-2))
                            .foregroundStyle(StudioColor.accent)
                        if let value = run.watchValues[expression] {
                            Text(verbatim: "= " + value)
                                .font(.code(-2))
                                .foregroundStyle(value.hasPrefix("⚠︎") ? AnyShapeStyle(StudioColor.failure) : AnyShapeStyle(.primary))
                                .lineLimit(1)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 4)
                        Button {
                            debugger.watches.removeAll { $0 == expression }
                        } label: {
                            Image(systemName: "xmark").font(.caption2).frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .help("Stop watching")
                        .accessibilityLabel("Stop watching")
                    }
                }
                TextField("Add an expression to watch", text: $newWatch)
                    .font(.code(-2))
                    .textFieldStyle(.plain)
                    .onSubmit {
                        let expression = newWatch.trimmingCharacters(in: .whitespaces)
                        if !expression.isEmpty, !debugger.watches.contains(expression) { debugger.watches.append(expression) }
                        newWatch = ""
                    }
            }
            if run.scopes.isEmpty {
                Text(run.isStopped ? "No variables." : "Variables show when the program pauses.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(run.scopes) { scope in
                VariableRow(node: scope, run: run, isScope: true)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }
}

private struct VariableRow: View {
    let node: VariableNode
    let run: DebugRun
    var isScope = false

    var body: some View {
        if node.hasChildren {
            DisclosureGroup(isExpanded: Binding(get: { node.isExpanded }, set: { open in
                node.isExpanded = open
                if open { Task { await node.load() } }
            })) {
                if let children = node.children {
                    ForEach(children) { VariableRow(node: $0, run: run) }
                } else {
                    ProgressView().controlSize(.mini)
                }
            } label: {
                label
            }
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Text(verbatim: node.name)
                .font(isScope ? .caption.weight(.semibold) : .code(-2))
                .foregroundStyle(isScope ? .secondary : StudioColor.accent)
            if !node.value.isEmpty {
                Text(verbatim: "= " + node.value)
                    .font(.code(-2))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
            }
            if let type = node.type, !type.isEmpty {
                Spacer(minLength: 4)
                Text(verbatim: type)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .help(Text(verbatim: node.value))
        .contextMenu {
            if !isScope {
                Button("Copy Value") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.value, forType: .string)
                }
                Button("Set Value…") {
                    if let value = TextPrompt.ask(String(localized: "New value of \(node.name)"), detail: String(localized: "An expression in the program's language."), value: node.value) {
                        run.setValue(node, to: value)
                    }
                }
                .disabled(!run.canSetValues || !run.isStopped || node.container == 0)
            }
        }
    }
}

private struct DebugConsole: View {
    let run: DebugRun
    @State private var expression = ""

    var body: some View {
        VStack(spacing: 0) {
            RunOutput(debug: run)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            TextField("Evaluate an expression", text: $expression)
                .textFieldStyle(.plain)
                .font(.code(-2))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .disabled(!run.isStopped)
                .onSubmit {
                    run.evaluate(expression)
                    expression = ""
                }
        }
    }
}
