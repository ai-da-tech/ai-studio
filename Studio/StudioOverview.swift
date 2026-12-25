import Containers
import LocalInference
import Orchestration
import Store
import SwiftUI

struct StudioOverview: View {
    let workspaces: TaskWorkspaces
    let jobs: ServerJobs
    let open: (UUID, UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var showsCosts = false
    @State private var showsHealth = false

    var body: some View {
        let projects = workspaces.workspaces.values.sorted { $0.project.name < $1.project.name }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mission Control").font(.title2.bold())
                Spacer()
                Button("Health Center") { showsHealth = true }
                    .sheet(isPresented: $showsHealth) { HealthCenter(workspaces: workspaces, jobs: jobs) }
                Button("Cost Center") { showsCosts = true }
                    .sheet(isPresented: $showsCosts) { UsageCostSheet(projects: projects) }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("Search open projects and tasks", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(projects, id: \.project.id) { workspace in
                        let matches = query.isEmpty || workspace.project.name.localizedCaseInsensitiveContains(query)
                        let tasks = workspace.tasks.filter { task in
                            if !query.isEmpty {
                                return matches || task.title.localizedCaseInsensitiveContains(query)
                                    || ("@" + (workspace.sessions[task.id]?.agent.id ?? task.assignee ?? "")).localizedCaseInsensitiveContains(query)
                            }
                            if task.status == .waiting || task.status == .running { return true }
                            guard let session = workspace.sessions[task.id] else { return false }
                            return session.canStop || session.queueCount > 0
                        }
                        if matches || !tasks.isEmpty {
                            GroupBox {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(verbatim: workspace.project.name).font(.headline)
                                    if let error = workspace.errorMessage { Text(verbatim: error).foregroundStyle(.red) }
                                    ForEach(workspace.sourceErrors.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                                        if let failure = workspace.sourceErrors[id] { Text(verbatim: failure).foregroundStyle(.orange) }
                                    }
                                    ForEach(tasks) { task in
                                        Divider()
                                        HStack {
                                            Circle().fill(task.status.color).frame(width: 8, height: 8).help(task.status.title)
                                            Button { open(workspace.project.id, task.id) } label: {
                                                Text(verbatim: task.title).fixedSize(horizontal: false, vertical: true)
                                            }.buttonStyle(.link)
                                            Spacer()
                                            if let agent = workspace.sessions[task.id]?.agent.id ?? task.assignee {
                                                Text(verbatim: "@" + agent).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        if let session = workspace.sessions[task.id] {
                                            AgentControls(session: session)
                                            SessionSteps(session: session)
                                        }
                                    }
                                    OverviewUsage(workspace: workspace)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            }
                        }
                    }
                    if projects.isEmpty { Text("No open projects") }
                }
            }
        }.padding(18).frame(minWidth: 520, idealWidth: 680, minHeight: 340, idealHeight: 540)
        #if DEBUG
        .task {
            if DebugSheet.wants("costs") {
                try? await Task.sleep(for: .seconds(2))
                showsCosts = true
            }
        }
        #endif
    }
}

private struct AgentControls: View {
    let session: AgentSession

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                AgentActivityLabel(session: session)
                Spacer()
                if session.runtimeTurnOpen {
                    Button(session.pauseRequested ? "Resume from this step" : "Pause before the next request or tool",
                           action: session.toggleStepPause)
                }
                if session.canStop {
                    Button("Stop the agent", systemImage: "stop.fill", action: session.stopByUser)
                }
            }
            if session.isRunning, let turn = session.turns.last {
                HStack {
                    if let engine = turn.engine { Text(verbatim: engine).lineLimit(1) }
                    Text(turn.asked, style: .timer).monospacedDigit().fixedSize()
                }.foregroundStyle(.secondary)
                if let step = turn.transcript.steps.last(where: { $0.state == .running }) {
                    Text(verbatim: step.tool + " " + step.subject).lineLimit(2).textSelection(.enabled)
                }
            }
            if session.queueCount > 0 {
                HStack {
                    Label(session.queueCount.formatted(), systemImage: "clock")
                    Button(session.queuePaused ? "Resume queue" : "Pause queue") { session.toggleQueuePause() }
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
    }
}

struct AgentActivityLabel: View {
    let session: AgentSession

    var body: some View {
        switch session.runState {
        case .awaitingApproval: Label("Waiting for approval", systemImage: "hand.raised").foregroundStyle(.orange)
        case .paused: Label("Paused", systemImage: "pause.circle")
        case .pausing: Label("Pausing after this step", systemImage: "pause.circle")
        case .preparingCopy: Label("Preparing working copy", systemImage: "folder")
        case .starting: Label("Starting agent", systemImage: "hourglass")
        case .running:
            TimelineView(.periodic(from: .now, by: 10)) { _ in
                if session.repetitiveTools {
                    Label("Repeated tool activity. Check whether the task is progressing.", systemImage: "repeat")
                        .foregroundStyle(.orange)
                } else if session.prolongedInspection {
                    Label("Extended investigation. Review the findings so far.", systemImage: "magnifyingglass")
                        .foregroundStyle(.orange)
                } else if session.awaitingProgress {
                    Label("No updates for two minutes", systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                        .help("A long command may still be running. Check the last step before stopping.")
                } else {
                    Label("Working", systemImage: "play.circle")
                }
            }
        case .background: Label("Working in background", systemImage: "gearshape.2")
        case .queuePaused: Label("Queue paused", systemImage: "pause.circle")
        case .idle: EmptyView()
        }
    }
}

private struct SessionSteps: View {
    let session: AgentSession
    @State private var expanded = false

    var body: some View {
        if session.turns.contains(where: { !$0.transcript.steps.isEmpty }) {
            DisclosureGroup("Tool history", isExpanded: $expanded) {
                if expanded {
                    ForEach(session.turns) { turn in
                        ForEach(turn.transcript.steps) { step in
                            DisclosureGroup {
                                Text(verbatim: step.output).font(.caption.monospaced()).textSelection(.enabled)
                            } label: {
                                Text(step.startedAt, style: .time)
                                Text(verbatim: step.tool + " " + step.subject).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct EngineHealth: View {
    @State private var expanded = true
    let filter: String
    let otherLines: [String]
    @AppStorage("ContainersEngine") private var chosen = ""

    var body: some View {
        DisclosureGroup("Engines and logs", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading) {
                    let engines = [ContainerService.shared, ContainerService.intel]
                    ForEach(engines, id: \.resourcesKey) { engine in
                        HStack {
                            Text(verbatim: engine.isIntel ? "Docker x86_64" : "Docker")
                            if chosen == engine.engine.socket.path(percentEncoded: false) || (chosen.isEmpty && !engine.isIntel) {
                                Image(systemName: "checkmark.circle").help("Selected engine")
                            }
                            Spacer()
                            if let activity = engine.activity { Text(verbatim: activity) }
                            else {
                                switch engine.state {
                                case .running: Text("Running")
                                case .stopped: Text("Stopped")
                                case .notCreated, .notInstalled: Text("Not set up")
                                case .failed(let reason): Text(verbatim: reason).foregroundStyle(.red)
                                }
                            }
                        }
                        if let failure = engine.problem { Text(verbatim: failure).foregroundStyle(.red) }
                    }
                    if !chosen.isEmpty && !engines.contains(where: { $0.engine.socket.path(percentEncoded: false) == chosen }) {
                        Text("External engine selected. Built-in agent tools are disabled.").foregroundStyle(.orange)
                    }
                    HStack {
                        Text(verbatim: "llama.cpp")
                        Spacer()
                        switch LocalEngine.llama.state {
                        case .running: Text(verbatim: LocalEngine.llama.servedModel ?? "llama.cpp")
                        case .starting: Text("Starting…")
                        case .stopped: Text("Stopped")
                        case .failed(let message): Text(verbatim: message).foregroundStyle(.red)
                        }
                    }
                    let lines = engines.flatMap { engine in
                        engine.log.map { (engine.isIntel ? "[x86_64] " : "[Docker] ") + $0 }
                    } + LocalEngine.llama.log.map { "[llama.cpp] " + $0 } + otherLines
                    let visible = lines.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }
                    if !visible.isEmpty {
                        let log = Text(verbatim: visible.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        ViewThatFits(in: .vertical) {
                            log.fixedSize(horizontal: false, vertical: true)
                            ScrollView { log }
                        }.frame(maxHeight: 180)
                    }
                }.task {
                    await ContainerService.shared.refresh()
                    await ContainerService.intel.refresh()
                }
            }
        }
    }
}

private struct OverviewUsage: View {
    let workspace: TaskWorkspace
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("Token usage", isExpanded: $expanded) {
            if expanded { ProjectSpendCard(workspace: workspace) }
        }
    }
}

struct HealthCenter: View {
    let workspaces: TaskWorkspaces
    let jobs: ServerJobs
    @State private var filter = ""
    @Environment(\.dismiss) private var dismiss

    private var connections: [String] {
        var lines: [String] = []
        for workspace in workspaces.workspaces.values.sorted(by: { $0.project.name < $1.project.name }) {
            let prefix = "[" + workspace.project.name + "] "
            if let error = workspace.errorMessage { lines.append(prefix + error) }
            for error in workspace.sourceErrors.values.sorted() { lines.append(prefix + error) }
            for error in workspace.databases.errors.values.sorted() { lines.append(prefix + error) }
            if let error = workspace.kubernetes.error { lines.append(prefix + error) }
            for db in workspace.databases.sql {
                let name = prefix + db.name + " · "
                switch db.state {
                case .failed(let reason): lines.append(name + reason)
                case .connecting: lines.append(name + String(localized: "Connecting…"))
                case .connected(let version): lines.append(name + version)
                }
                for statement in db.console.slowQueries.prefix(5) {
                    lines.append(name + String(localized: "Slow query") + " · " + statement.duration.formatted())
                }
            }
            for db in workspace.databases.mongo {
                let name = prefix + db.name + " · "
                switch db.state {
                case .failed(let reason): lines.append(name + reason)
                case .connecting: lines.append(name + String(localized: "Connecting…"))
                case .connected: lines.append(name + String(localized: "Connected"))
                }
            }
            for cluster in workspace.kubernetes.clusters {
                let name = prefix + cluster.context.name + " · "
                switch cluster.state {
                case .failed(let reason): lines.append(name + reason)
                case .connecting: lines.append(name + String(localized: "Connecting…"))
                case .connected(let version): lines.append(name + version)
                }
            }
        }
        return lines
    }

    var body: some View {
        let lines = connections
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Health Center").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("Filter logs", text: $filter)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    EngineHealth(filter: filter, otherLines: lines + serverLines)
                    if let failure = jobs.errorMessage { Text(verbatim: failure).foregroundStyle(.red) }
                    if !lines.isEmpty {
                        Text("Project connections").bold()
                        ForEach(lines.indices, id: \.self) { i in
                            if filter.isEmpty || lines[i].localizedCaseInsensitiveContains(filter) {
                                Text(verbatim: lines[i]).textSelection(.enabled)
                            }
                        }
                    }
                    ForEach(jobs.jobs) { job in
                        let state = job.jobState?.title ?? (job.state == "scheduling" ? String(localized: "Confirming schedule…") : job.state)
                        let title = job.server + " · " + job.name + " · " + state
                        if filter.isEmpty || title.localizedCaseInsensitiveContains(filter) || job.log.localizedCaseInsensitiveContains(filter) {
                            DisclosureGroup(title) {
                                Text(verbatim: String(job.log.suffix(16000))).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(18).frame(minWidth: 500, idealWidth: 660, minHeight: 340, idealHeight: 520)
    }

    private var serverLines: [String] {
        jobs.jobs.prefix(20).flatMap { job in
            job.log.suffix(4096).split(separator: "\n").suffix(10).map { "[" + job.name + "] " + $0 }
        }
    }
}
