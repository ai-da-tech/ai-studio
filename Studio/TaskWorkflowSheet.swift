import AgentKit
import Environments
import Store
import SwiftUI

struct TaskWorkflowSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var flow: TaskWorkflow
    @State private var showsCascade = false
    @State private var startsDelivery = false
    @AppStorage private var saved: Data
    @AppStorage private var template: Data
    @AppStorage private var extendedModel: String

    init(task: ProjectTask, workspace: TaskWorkspace) {
        self.task = task
        self.workspace = workspace
        _extendedModel = AppStorage(wrappedValue: "", "ExtendedModel." + task.projectID.uuidString)
        let key = "TaskWorkflow." + task.id.uuidString
        _saved = AppStorage(wrappedValue: Data(), key)
        _template = AppStorage(wrappedValue: Data(), "ProjectWorkflow." + workspace.project.id.uuidString)
        _flow = State(initialValue: UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode(TaskWorkflow.self, from: $0)
        } ?? TaskWorkflow())
    }

    private var entries: [TaskEntry] { workspace.entries[task.id] ?? [] }
    private var busy: Bool { workspace.cascade(for: task.id)?.active == true || workspace.branchActivity[task.id]?.working == true }
    private var agents: [String] { workspace.agents.map(\.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Task workflow").font(.title2.bold())
                Spacer()
                if task.parentID == nil || workspace.cascade(for: task.id)?.active == true {
                    Button("Task cascade", systemImage: "point.3.connected.trianglepath.dotted") { showsCascade = true }
                        .disabled(workspace.deliveryCycles[task.id] != nil || flow.stages.contains { $0.started != nil && !$0.accepted })
                }
            }
            .sheet(isPresented: $showsCascade) { CascadeSheet(workspace: workspace, task: task) }
            Text(verbatim: task.title).foregroundStyle(.secondary).lineLimit(2)
            if workspace.project.team.isEmpty, workspace.project.engines.values.contains(where: { !$0.model.isEmpty }) {
                Picker("Project model for complex tasks or 2,000+ characters", selection: $extendedModel) {
                    Text("Use role settings").tag("")
                    ForEach(agents, id: \.self) { role in
                        if let engine = workspace.project.engines[role], !engine.model.isEmpty, !engine.provider.isEmpty {
                            Text(verbatim: engine.provider + " · " + engine.model + " (@" + role + ")").tag(role)
                        }
                    }
                }.help("Only applies to roles with the same project provider. Chat settings take priority.")
            }
            if task.parentID == nil {
                if let cycle = workspace.deliveryCycles[task.id] {
                    HStack {
                        if let worker = cycle.agent {
                            Text(verbatim: "@" + worker + " · \(cycle.fixes)/2")
                        } else if cycle.phase == .confirmation {
                            Text("Review the diff and confirm the merge in Code review.")
                        } else if cycle.phase == .finished {
                            Text("Release check completed")
                        } else { Text("Automatic handoff stopped") }
                        Spacer()
                        Button("End automatic handoffs") { workspace.deliveryCycles[task.id] = nil }
                    }
                } else {
                    Button("Develop, review and track release…") { startsDelivery = true }
                        .disabled(busy || task.status == .done || !flow.stages.isEmpty || workspace.leadID == nil ||
                                  !Set(["dev", "review", "devops"]).isSubset(of: Set(agents)))
                        .help("Requires a lead, @dev, @review and @devops, and an empty workflow.")
                        .confirmationDialog("Start automatic handoffs?", isPresented: $startsDelivery) {
                            Button("Start") {
                                guard let lead = workspace.leadID else { return }
                                let cycle = DeliveryCycle(lead: lead)
                                workspace.deliveryCycles[task.id] = cycle
                                workspace.runDeliveryStage(task, cycle: cycle)
                                dismiss()
                            }
                        } message: {
                            Text("Open a PR or MR, review CI and allow up to two fixes. You confirm the merge. Then check release and deployment status without publishing.")
                        }
                }
            }
            HStack {
                Menu("Templates") {
                    Button("Develop and review") {
                        preset([("architect", String(localized: "Propose a solution and identify risks.")),
                                ("dev", String(localized: "Implement the agreed changes and run tests.")),
                                ("review", String(localized: "Review the diff, tests and remaining risks."))])
                    }
                    Button("Investigate an incident") {
                        preset([("devops", String(localized: "Collect logs and metrics without changing the environment.")),
                                ("architect", String(localized: "Identify the cause and propose a fix."))])
                    }
                    Button("Fix a bug") {
                        preset([("dev", String(localized: "Reproduce the issue and add a failing regression test.")),
                                ("dev", String(localized: "Implement the agreed changes and run tests.")),
                                ("review", String(localized: "Review the diff, tests and remaining risks."))])
                    }
                    Button("Prepare a release") {
                        preset([("review", String(localized: "Review the diff, tests and remaining risks.")),
                                ("lead", String(localized: "Draft release notes and a rollback plan without publishing."))])
                    }
                    if let custom = try? JSONDecoder().decode(TaskWorkflow.self, from: template) {
                        Button("Use project template") { flow = custom.template }
                    }
                }
                .fixedSize()
                .disabled(!flow.stages.isEmpty)
                Button("Save as project template") { template = (try? JSONEncoder().encode(flow.template)) ?? template }
                    .disabled(flow.stages.isEmpty)
                Spacer()
                Menu("Add stage", systemImage: "plus") {
                    ForEach(agents, id: \.self) { role in
                        Menu("@" + role) {
                            Button("Empty stage") { flow.stages.append(.init(agent: role, instructions: "")) }
                            let settings = workspace.project.roleSkills[role] ?? RoleSkills()
                            let shared = BuiltInSkills.enabled().filter { settings.gives(shared: $0.name) }
                            ForEach((settings.own.map(\.name) + shared.map(\.name)).sorted(), id: \.self) { name in
                                Button(name) {
                                    flow.stages.append(.init(agent: role, instructions: String(localized: "Use skill") + " \(name). "))
                                }
                            }
                        }
                    }
                }
            }
            .disabled(busy || workspace.deliveryCycles[task.id] != nil)
            if !flow.stages.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(flow.stages) { stage in
                            if stage.id != flow.stages.first?.id { Image(systemName: "arrow.right") }
                            Label("@" + stage.agent, systemImage: stage.accepted ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(stage.id == flow.current?.id ? Color.accentColor : Color.secondary)
                        }
                    }
                }
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($flow.stages) { $stage in
                        stageRow($stage)
                    }
                    if flow.stages.isEmpty {
                        ContentUnavailableView("Choose a template or add a stage", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                }
            }
            Text("Run one stage at a time. Review the answer before accepting it. The next agent receives the task history.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                ProgressView(value: Double(flow.stages.count(where: \.accepted)), total: Double(max(1, flow.stages.count)))
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 640, height: 540)
        .onChange(of: flow) { persist() }
    }

    private func persist() { if let data = try? JSONEncoder().encode(flow) { saved = data } }

    private func preset(_ steps: [(String, String)]) {
        flow = TaskWorkflow(stages: steps.map { .init(agent: $0.0, instructions: $0.1) })
    }

    @ViewBuilder private func stageRow(_ binding: Binding<TaskWorkflow.Stage>) -> some View {
        let stage = binding.wrappedValue
        let index = flow.stages.firstIndex { $0.id == stage.id } ?? 0
        let current = flow.current?.id == stage.id
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: "\(index + 1)").font(.headline.monospacedDigit())
                AgentAvatar(agentID: stage.agent)
                Picker("Agent", selection: binding.agent) {
                    ForEach(agents, id: \.self) { Text(verbatim: "@" + $0).tag($0) }
                    if !agents.contains(stage.agent) { Text(verbatim: "@\(stage.agent) — ?").tag(stage.agent) }
                }.labelsHidden().frame(width: 150).disabled(stage.started != nil)
                Spacer()
                if stage.accepted {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if current {
                    if stage.answer(in: entries) != nil {
                        Button("Accept stage") { flow.accept(stage.id, entries: entries) }
                    }
                    Button(stage.started == nil ? "Run stage" : "Retry") {
                        guard !busy, let worker = workspace.agents.first(where: { $0.id == stage.agent }),
                              flow.start(stage.id, available: Set(agents)) else { return }
                        persist()
                        workspace.handOff(task, to: worker, note: stage.instructions)
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!agents.contains(stage.agent) || stage.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || task.status == .done)
                }
                Button { flow.stages.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                    .disabled(index == 0 || stage.started != nil || flow.stages[index - 1].started != nil)
                    .accessibilityLabel("Move up")
                Button { flow.stages.removeAll { $0.id == stage.id } } label: { Image(systemName: "minus.circle") }
                    .accessibilityLabel("Remove stage")
            }
            TextField("Instructions", text: binding.instructions, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...5).disabled(stage.started != nil)
            if let answer = stage.answer(in: entries) {
                DisclosureGroup("Answer") { Text(verbatim: answer).textSelection(.enabled).font(.callout) }
            }
        }
        .padding(12)
        .background(current ? Color.accentColor.opacity(0.09) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .disabled(busy)
    }
}
