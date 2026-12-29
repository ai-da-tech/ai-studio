import Orchestration
import Store
import SwiftUI

struct GoalOverviewSheet: View {
    let workspace: TaskWorkspace
    let goal: ProjectTask
    @Environment(\.dismiss) private var dismiss
    @AppStorage private var tokenLimit: Int
    @AppStorage private var minuteLimit: Int
    @AppStorage("cost.usdPerMillion") private var prices = Data()
    @AppStorage private var projectLimit: Int
    @AppStorage private var agentLimit: Int
    @State private var controls: GoalControls
    @State private var summary: Result<GoalOverview, Error>?

    init(workspace: TaskWorkspace, goal: ProjectTask) {
        self.workspace = workspace
        self.goal = goal
        _controls = State(initialValue: workspace.goalControls[goal.id] ?? GoalControls(goal: goal.id))
        _projectLimit = AppStorage(wrappedValue: 0, "queue.project." + goal.projectID.uuidString)
        _agentLimit = AppStorage(wrappedValue: 0, "queue.agent." + goal.projectID.uuidString)
        _tokenLimit = AppStorage(wrappedValue: 0, "goal.tokens." + goal.id.uuidString)
        _minuteLimit = AppStorage(wrappedValue: 0, "goal.minutes." + goal.id.uuidString)
    }

    private struct Refresh: Equatable {
        let tasks: [ProjectTask]
        let version: Int
        let rates: Data
    }

    var body: some View {
        let current = workspace.task(goal.id) ?? goal
        let rows = KanbanSettings.rows(workspace.subtasks(of: goal.id), expanded: nil, children: workspace.subtasks)
        let tasks = [current] + rows.map(\.task)
        let key = Refresh(tasks: workspace.tasks, version: workspace.spendVersion, rates: prices)
        VStack(alignment: .leading) {
            HStack {
                Text("Goal overview").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: current.title).lineLimit(2).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch summary {
                    case .none: ProgressView()
                    case .failure(let error): Text(verbatim: error.localizedDescription).foregroundStyle(.red)
                    case .success(let data):
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Goal budgets").font(.headline)
                                budget("Tokens including cache reads", value: data.tokens, limit: $tokenLimit)
                                budget("Minutes since creation", value: GoalOverview.elapsedMinutes(current, now: context.date), limit: $minuteLimit)
                                Text("Zero disables a limit. Time includes pauses.").font(.caption).foregroundStyle(.secondary)
                                Divider()
                                Toggle("Stop once at the first limit reached", isOn: $controls.stopAtLimit)
                                    .onChange(of: controls.stopAtLimit) {
                                        if controls.stopAtLimit { controls.stopped = false }
                                        controls.update(workspace, goal: goal.id)
                                    }
                                if controls.stopped { Text("Budget reached. Automatic starts cleared.").foregroundStyle(.orange) }
                                Text("Automation applies while this workspace is open. Checks run every five seconds.").font(.caption)
                                Toggle("Start selected tasks when prerequisites are done", isOn: $controls.queue.autoStart)
                                    .onChange(of: controls.queue.autoStart) { controls.update(workspace, goal: goal.id) }
                                if controls.queue.autoStart {
                                    queueSettings
                                    Toggle("Choose the least busy agent", isOn: $controls.queue.balance)
                                    if controls.queue.balance {
                                        ForEach(workspace.agents, id: \.id) { agent in
                                            Toggle(isOn: Binding(get: { controls.queue.pool.contains(agent.id) }, set: { enabled in
                                                if enabled { controls.queue.pool.insert(agent.id) } else { controls.queue.pool.remove(agent.id) }
                                            })) { Text(verbatim: "@" + agent.id) }
                                        }
                                    }
                                }
                                if !controls.decisions.isEmpty {
                                    DisclosureGroup("Automatic assignment log") {
                                        ForEach(controls.decisions.indices, id: \.self) { i in
                                            Text(verbatim: controls.decisions[i]).font(.caption).textSelection(.enabled)
                                        }
                                    }
                                }
                                dependencyGraph(tasks, data)
                                Text("Tasks and prerequisites").font(.headline)
                                ForEach(tasks) { task in
                                    taskRow(task, blockers: data.blockers[task.id] ?? [])
                                }
                            }
                        }
                        Divider()
                        Text("Running tasks across this project").font(.headline)
                        let load = GoalOverview.loadByAgent(key.tasks)
                        ForEach(Set(workspace.agents.map(\.id)).union(load.keys).sorted(), id: \.self) { agent in
                            LabeledContent { Text(load[agent, default: 0].formatted()) } label: { Text(verbatim: "@" + agent) }
                        }
                        Divider()
                        Text("Goal usage by agent and model").font(.headline)
                        amount(data.bill)
                        if data.usage.isEmpty { Text("No usage recorded yet.") }
                        ForEach(data.usage.keys.sorted { ($0.agent, $0.provider, $0.model) < ($1.agent, $1.provider, $1.model) }, id: \.self) { key in
                            if let item = data.usage[key] {
                                HStack {
                                    Text(verbatim: "@\(key.agent) · \(key.provider) · \(key.model)")
                                    Spacer()
                                    Text(verbatim: (item.estimated ? "≈ " : "") + item.tokens.formatted())
                                }
                                if let bill = data.bills[key] { amount(bill) }
                                LabeledContent("Usage records", value: item.records.formatted()).font(.caption)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }
        .padding(20).frame(minWidth: 540, idealWidth: 640, minHeight: 420, idealHeight: 620)
        .onAppear {
            workspace.goalControls[goal.id] = controls
            if UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goal.id)) {
                controls.queue.requests.removeAll()
                controls.paused = false
            }
        }
        .task(id: key) {
            guard let store = workspace.store, let usage = workspace.usage else {
                summary = .failure(CocoaError(.fileReadUnknown))
                return
            }
            let ids = tasks.map(\.id)
            let project = current.projectID
            let result = await Task.detached(priority: .utility) {
                Result {
                    try GoalOverview(tasks: key.tasks, links: store.projectDependencies(project), records: usage.records(ofTasks: ids),
                                     rates: (try? JSONDecoder().decode([String: TokenRates].self, from: key.rates)) ?? [:])
                }
            }.value
            if !Task.isCancelled { summary = result }
        }
    }

    private var queueSettings: some View {
        VStack(alignment: .leading) {
            if controls.paused && !controls.queue.requests.isEmpty {
                Button("Resume restored queue") {
                    controls.paused = false
                    controls.update(workspace, goal: goal.id)
                }
            }
            Text("Automatic starts across this project. Zero means unlimited.").font(.caption)
            Stepper("Project limit: \(projectLimit)", value: $projectLimit, in: 0...1000)
            Stepper("Limit per agent: \(agentLimit)", value: $agentLimit, in: 0...1000)
        }
    }

    @ViewBuilder private func amount(_ bill: UsageBill) -> some View {
        if let total = bill.subtotal {
            LabeledContent("Subtotal with known rates", value: total.formatted(.currency(code: "USD").precision(.fractionLength(2...8))))
        }
        if bill.missing > 0 {
            LabeledContent("Records excluded from cost (missing rates)", value: bill.missing.formatted()).font(.caption)
        }
    }

    @ViewBuilder private func dependencyGraph(_ tasks: [ProjectTask], _ data: GoalOverview) -> some View {
        if tasks.contains(where: { data.prerequisites[$0.id] != nil }) {
            DisclosureGroup("Dependency graph") {
                ForEach(tasks) { target in
                    ForEach(data.prerequisites[target.id] ?? []) { source in
                        HStack {
                            StatusDot(status: source.status)
                            Button { open(source) } label: { Text(verbatim: source.title) }
                            Image(systemName: "arrow.right")
                            StatusDot(status: target.status)
                            Button { open(target) } label: { Text(verbatim: target.title) }
                        }.buttonStyle(.link)
                    }
                }
            }
        }
    }

    private func budget(_ title: LocalizedStringKey, value: Int, limit: Binding<Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value.formatted()).monospacedDigit()
            if limit.wrappedValue > 0 && value >= limit.wrappedValue {
                Label("Limit reached", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            TextField("Limit", value: Binding(get: { limit.wrappedValue }, set: { limit.wrappedValue = max(0, $0) }), format: .number)
                .frame(width: 108).multilineTextAlignment(.trailing).accessibilityLabel(title)
        }
    }

    private func taskRow(_ task: ProjectTask, blockers: [ProjectTask]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                StatusDot(status: task.status)
                Button { open(task) } label: { Text(verbatim: task.title) }.buttonStyle(.link)
                Spacer()
                if let agent = task.assignee { Text(verbatim: "@" + agent) }
                Text(task.status.title).foregroundStyle(.secondary)
            }
            if let request = controls.queue.requests[task.id] {
                Picker("Queue priority", selection: Binding(get: { request.priority }, set: { controls.queue.requests[task.id]?.priority = $0 })) {
                    Text("Urgent").tag(GoalQueue.Priority.urgent)
                    Text("Normal").tag(GoalQueue.Priority.normal)
                    Text("Background").tag(GoalQueue.Priority.background)
                }.pickerStyle(.segmented)
                if request.failed {
                    Button("Retry assignment") {
                        controls.queue.requests[task.id]?.failed = false
                        controls.update(workspace, goal: goal.id)
                    }
                }
                Button("Cancel automatic start") { controls.queue.requests[task.id] = nil }
            } else if controls.queue.autoStart, GoalAutomation.eligible(task, under: workspace.task(goal.id) ?? goal),
                      !UserDefaults.standard.bool(forKey: TaskExecution.soloKey(goal.id)) {
                if controls.queue.balance {
                    Button("Queue with selected agents") { enqueue(task, choices: controls.queue.pool) }.disabled(controls.queue.pool.isEmpty)
                } else {
                    Menu("Queue with agent") {
                        ForEach(workspace.agents, id: \.id) { agent in
                            Button { enqueue(task, choices: [agent.id]) } label: { Text(verbatim: "@" + agent.id) }
                        }
                    }
                }
            }
            if task.status != .done {
                ForEach(blockers) { other in
                    HStack {
                        Text("Depends on")
                        Button { open(other) } label: { Text(verbatim: other.title) }.buttonStyle(.link)
                    }.font(.caption)
                }
            }
            if let session = workspace.sessions[task.id] {
                if session.awaitingProgress {
                    Label("No activity for at least two minutes. Check the task before retrying.", systemImage: "clock")
                        .foregroundStyle(.orange)
                }
            }
            if workspace.sessions[task.id]?.canStop == true ||
                (controls.queue.autoStart && GoalAutomation.eligible(task, under: workspace.task(goal.id) ?? goal)) {
                ParallelTaskNotice(workspace: workspace, task: task)
            }
        }
    }

    private func enqueue(_ task: ProjectTask, choices: Set<String>) {
        if controls.queue.requests.isEmpty { controls.paused = false }
        controls.queue.enqueue(task.id, choices: choices)
        controls.update(workspace, goal: goal.id)
    }

    private func open(_ item: ProjectTask) {
        dismiss()
        NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: item.id)
    }
}
