import Orchestration
import Store
import SwiftUI

struct CascadeSheet: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @Environment(\.dismiss) private var dismiss
    @AppStorage private var solo: Bool
    @AppStorage private var assignment: String

    init(workspace: TaskWorkspace, task: ProjectTask) {
        self.workspace = workspace
        self.task = task
        _solo = AppStorage(wrappedValue: false, TaskExecution.soloKey(task.id))
        _assignment = AppStorage(wrappedValue: "", workspace.assignmentTemplateKey)
    }

    @State private var templates: [CascadePlan] = []
    @State private var plan = CascadePlan(name: String(localized: "Develop and review"), main: [
        .init("dev", String(localized: "Implement the task and run checks.")),
        .init("review", String(localized: "Review the changes. Return FIX with findings if needed."))
    ])
    @State private var replacing = false
    @State private var starting = false
    private var run: TaskCascade? { workspace.cascade(for: task.id) }
    private var roles: [String] { workspace.agents.map(\.id) }
    private var available: Bool {
        (plan.branches.flatMap(\.steps) + plan.main).allSatisfy { roles.contains($0.agent) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Task cascade", systemImage: "point.3.connected.trianglepath.dotted").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: task.title).foregroundStyle(.secondary).lineLimit(1)
            if let error = workspace.errorMessage { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let run {
                        progress(run)
                        Divider()
                    }
                    if run?.active != true && task.parentID == nil { editor }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20).frame(width: 720, height: 610)
        .onAppear { reload() }
    }

    private func reload() {
        guard let saved = workspace.perform({ try $0.cascadeTemplates(project: workspace.project.id) }) else { return }
        templates = saved
        if !saved.contains(where: { $0.name == assignment }) { assignment = "" }
    }

    private func save() {
        if workspace.perform({ try $0.saveTemplate(plan, project: workspace.project.id) }) != nil { reload() }
    }

    @ViewBuilder private var editor: some View {
        HStack {
            Menu("Templates") {
                ForEach(templates, id: \.name) { item in
                    Button(item.name) { plan = item }
                }
            }.disabled(templates.isEmpty).fixedSize()
            TextField("Template name", text: $plan.name)
            Button("Save template") {
                if templates.contains(where: { $0.name == plan.name }) { replacing = true } else { save() }
            }.disabled(!plan.valid)
            .confirmationDialog("Replace this template?", isPresented: $replacing) {
                Button("Replace", role: .destructive) { save() }
            }
            Button("Delete template", systemImage: "trash", role: .destructive) {
                if workspace.perform({ try $0.removeTemplate(plan.name, project: workspace.project.id) }) != nil { reload() }
            }.labelStyle(.iconOnly).disabled(!templates.contains { $0.name == plan.name })
        }
        if let lead = workspace.leadID {
            Picker("New lead assignments", selection: $assignment) {
                Text("No automatic cascade").tag("")
                ForEach(templates, id: \.name) { item in
                    if let first = item.main.first, item.acceptsAssignment(to: first.agent, lead: lead) {
                        Text(verbatim: item.name + " · @" + first.agent).tag(item.name)
                    }
                }
            }
            Text("Applies to new subtasks assigned to the first role. Choose a saved sequence without branches or the lead. The final report returns to the lead.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Text("Parallel branches").font(.headline)
        Text("Branches run in separate subtasks. Use independent work. The main sequence waits for every branch and receives its report.")
            .font(.callout).foregroundStyle(.secondary)
        ForEach($plan.branches) { $branch in
            GroupBox {
                VStack(alignment: .leading) {
                    HStack {
                        TextField("Branch name", text: $branch.title)
                        Button("Remove branch", systemImage: "minus.circle") { plan.branches.removeAll { $0.id == branch.id } }
                    }
                    steps($branch.steps)
                }
            }
        }
        Button("Add parallel branch", systemImage: "plus") {
            plan.branches.append(.init("", steps: [.init(roles.first ?? "", "")]))
        }.disabled(plan.branches.count >= 8)
        Divider()
        Text("Main sequence").font(.headline)
        steps($plan.main)
        Text("PASSED advances one stage. FIX returns to the previous stage in the same branch. BLOCKED or an invalid reply pauses the branch.")
            .font(.callout).foregroundStyle(.secondary)
        HStack {
            Stepper(value: $plan.limit, in: 0...5) {
                HStack { Text("Fixes per branch"); Text(verbatim: "\(plan.limit)") }
            }.fixedSize()
            Spacer()
            Button("Start cascade") { starting = true }.buttonStyle(.borderedProminent)
                .disabled(solo || !plan.valid || !available || task.status == .done || workspace.branchActivity[task.id]?.working == true)
                .confirmationDialog("Start automatic handoffs?", isPresented: $starting) {
                    Button("Start") { workspace.startCascade(plan, on: task.id) }
                } message: { Text("Stages run automatically with the project’s existing permissions. The final result waits for you.") }
        }
        if solo {
            Button("Allow delegation for this task") { workspace.setSolo(false, goal: task.id, keeping: task.id) }
        }
        if !available { Text("Choose available project agents for every stage.").foregroundStyle(.orange) }
    }

    private func steps(_ list: Binding<[CascadePlan.Step]>) -> some View {
        VStack(alignment: .leading) {
            ForEach(list) { $step in
                HStack(alignment: .top) {
                    Picker("Agent", selection: $step.agent) {
                        ForEach(roles.contains(step.agent) ? roles : [step.agent] + roles, id: \.self) { role in
                            Text(verbatim: "@" + role).tag(role)
                        }
                    }.labelsHidden().frame(width: 120)
                    TextField("Stage instructions", text: $step.instruction, axis: .vertical).lineLimit(1...5)
                    Toggle("Confirm first", isOn: $step.confirm)
                    Button("Move up", systemImage: "arrow.up") {
                        if let i = list.wrappedValue.firstIndex(where: { $0.id == step.id }), i > 0 {
                            list.wrappedValue.swapAt(i, i - 1)
                        }
                    }.labelStyle(.iconOnly).disabled(step.id == list.wrappedValue.first?.id)
                    Button("Remove stage", systemImage: "minus.circle") {
                        list.wrappedValue.removeAll { $0.id == step.id }
                    }.labelStyle(.iconOnly)
                }
            }
            Button("Add stage", systemImage: "plus") { list.wrappedValue.append(.init(roles.first ?? "", "")) }
        }
    }

    private func progress(_ run: TaskCascade) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: run.plan.name).font(.headline)
                Spacer()
                if run.active {
                    Button("Stop cascade", role: .destructive) { workspace.stopCascade(run.root) }
                } else if run.stopped { Text("Stopped") }
                else { Label("Cascade completed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            ForEach(run.paths) { path in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(verbatim: path.title).bold()
                            Spacer()
                            Text("Fixes per branch")
                            Text(verbatim: "\(path.fixes)/\(run.plan.limit)").monospacedDigit()
                        }
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(Array(path.steps.enumerated()), id: \.element.id) { i, step in
                                    if i > 0 { Image(systemName: "arrow.right") }
                                    Label("@" + step.agent, systemImage: i < path.index ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(i == path.index ? Color.accentColor : Color.secondary)
                                }
                            }
                        }
                        if let step = path.step, run.active {
                            Text(verbatim: step.instruction)
                            if let reason = path.blocked { Text(reason.label).foregroundStyle(.orange) }
                            if run.ready(path.id) {
                                Button(path.blocked == nil ? "Run stage" : "Retry stage") {
                                    workspace.advanceCascade(root: run.root, task: path.id, approved: true)
                                }
                            } else if path.token != nil { ProgressView().controlSize(.small) }
                            else { Text("Waiting for parallel branches") }
                        }
                        if !path.feedback.isEmpty {
                            Text(verbatim: path.feedback).font(.callout).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            DisclosureGroup("Transition history") {
                ForEach(run.events.reversed()) { item in
                    if let path = run.paths.first(where: { $0.id == item.task }) {
                        HStack {
                            Text(item.at, style: .time)
                            Text(verbatim: path.title + " · @" + path.steps[item.index].agent)
                            Spacer()
                            Text(item.result.label)
                        }
                    }
                }
            }
        }
    }
}

private extension TaskCascade.Result {
    var label: LocalizedStringKey {
        switch self {
        case .passed: "Passed"
        case .fix: "Changes requested"
        case .blocked: "Blocked"
        case .limit: "Fix limit reached"
        case .interrupted: "Interrupted. Check previous actions before retrying."
        case .invalid: "Missing or invalid stage result"
        }
    }
}
