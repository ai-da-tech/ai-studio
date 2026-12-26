import AgentKit
import Environments
import Orchestration
import Store
import SwiftUI

struct CascadeSheet: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @Environment(\.dismiss) private var dismiss
    @AppStorage private var extendedModel: String
    @AppStorage private var choose: Bool
    @AppStorage private var solo: Bool
    @AppStorage private var assignment: String

    init(workspace: TaskWorkspace, task: ProjectTask) {
        self.workspace = workspace
        self.task = task
        _extendedModel = AppStorage(wrappedValue: "", "ExtendedModel." + task.projectID.uuidString)
        _choose = AppStorage(wrappedValue: false, workspace.assignmentTemplateKey + ".choose")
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
        workspace.canRun(plan)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Task cascade", systemImage: "point.3.connected.trianglepath.dotted").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: task.title).foregroundStyle(.secondary).lineLimit(1)
            if workspace.project.team.isEmpty, workspace.project.engines.values.contains(where: { !$0.model.isEmpty }) {
                Picker("Project model for complex tasks or 2,000+ characters", selection: $extendedModel) {
                    Text("Use role settings").tag("")
                    ForEach(roles, id: \.self) { role in
                        if let engine = workspace.project.engines[role], !engine.model.isEmpty, !engine.provider.isEmpty {
                            Text(verbatim: engine.provider + " · " + engine.model + " (@" + role + ")").tag(role)
                        }
                    }
                }.help("Only applies to roles with the same project provider. Chat settings take priority.")
            }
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
        if let lead = workspace.leadID, !saved.contains(where: {
            $0.name == assignment && $0.acceptsAssignment(to: $0.main.first?.agent ?? "", lead: lead)
        }) { assignment = "" }
    }

    private func save() {
        if workspace.perform({ try $0.saveTemplate(plan, project: workspace.project.id) }) != nil { reload() }
    }

    @ViewBuilder private var editor: some View {
        HStack {
            Menu("Templates") {
                ForEach(presets, id: \.name) { item in
                    Button(item.name) { plan = item }
                }
                Divider()
                ForEach(templates, id: \.name) { item in
                    Button(item.name) { plan = item }
                }
            }.fixedSize()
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
            Toggle("Let the lead choose a saved cascade", isOn: $choose)
            Picker("New lead assignments", selection: $assignment) {
                Text("No automatic cascade").tag("")
                ForEach(templates, id: \.name) { item in
                    if let first = item.main.first, item.acceptsAssignment(to: first.agent, lead: lead) {
                        Text(verbatim: item.name + " · @" + first.agent).tag(item.name)
                    }
                }
            }
            Text("The last stage must report automatically to the lead.").font(.callout).foregroundStyle(.secondary)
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
        if let lead = workspace.leadID, !plan.main.contains(where: { $0.deliveryLead != nil }) {
            Button("Add delivery cycle", systemImage: "plus") { plan.main.append(delivery(lead)) }
        }
        Text("PASSED advances one stage. FIX returns to the selected earlier stage. BLOCKED or an invalid reply pauses the branch.")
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
                VStack(alignment: .leading) {
                    HStack {
                        if let lead = step.deliveryLead {
                            Text(verbatim: "@dev → @review → @" + lead + " → Merge → @devops")
                        } else {
                            rolePicker($step)
                        }
                        Spacer()
                        Toggle("Confirm first", isOn: $step.confirm)
                        Toggle("Require acceptance", isOn: Binding(get: { step.acceptResult == true }, set: { step.acceptResult = $0 }))
                        controls(list, step: step)
                    }
                    TextField("Stage instructions", text: $step.instruction, axis: .vertical).lineLimit(1...5)
                    if step.deliveryLead == nil {
                        let earlier = Array(list.wrappedValue.prefix { $0.id != step.id })
                        if !earlier.isEmpty || step.fixTarget != nil {
                            Picker("Return on FIX", selection: $step.fixTarget) {
                                Text("Previous stage").tag(UUID?.none)
                                ForEach(Array(earlier.enumerated()), id: \.element.id) { index, target in
                                    Text(verbatim: "\(index + 1). @\(target.agent)").tag(Optional(target.id))
                                }
                            }.fixedSize()
                            if let target = step.fixTarget, !earlier.contains(where: { $0.id == target }) {
                                Text("Choose an earlier stage for FIX.").foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
            if list.wrappedValue.last?.deliveryLead == nil {
                Menu("Add stage", systemImage: "plus") {
                    ForEach(roles, id: \.self) { role in
                        Menu("@" + role) {
                            Button("Empty stage") { list.wrappedValue.append(.init(role, "")) }
                            let settings = workspace.project.roleSkills[role] ?? RoleSkills()
                            let shared = BuiltInSkills.enabled().filter { settings.gives(shared: $0.name) }
                            ForEach((settings.own.map(\.name) + shared.map(\.name)).sorted(), id: \.self) { name in
                                Button(name) {
                                    list.wrappedValue.append(.init(role, String(localized: "Use skill") + " \(name). "))
                                }
                            }
                        }
                    }
                }
            }

        }
    }

    private func rolePicker(_ binding: Binding<CascadePlan.Step>) -> some View {
        let step = binding.wrappedValue
        return Picker("Agent", selection: binding.agent) {
            ForEach(roles.contains(step.agent) ? roles : [step.agent] + roles, id: \.self) { role in
                Text(verbatim: "@" + role).tag(role)
            }
        }.labelsHidden().frame(width: 120)
    }

    @ViewBuilder private func controls(_ list: Binding<[CascadePlan.Step]>, step: CascadePlan.Step) -> some View {
        Button("Move up", systemImage: "arrow.up") {
            if let i = list.wrappedValue.firstIndex(where: { $0.id == step.id }), i > 0 {
                list.wrappedValue.swapAt(i, i - 1)
            }
        }.labelStyle(.iconOnly).disabled(step.deliveryLead != nil || step.id == list.wrappedValue.first?.id)
        Button("Remove stage", systemImage: "minus.circle") {
            list.wrappedValue.removeAll { $0.id == step.id }
        }.labelStyle(.iconOnly)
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
                            if let cycle = path.delivery {
                                if let role = cycle.agent { Text(verbatim: "@" + role) }
                                Text(verbatim: "\(cycle.fixes)/2").monospacedDigit()
                            } else {
                                Text("Fixes per branch")
                                Text(verbatim: "\(path.fixes)/\(run.plan.limit)").monospacedDigit()
                            }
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
                            if let answer = path.pendingAnswer {
                                Text(verbatim: answer).textSelection(.enabled)
                                HStack {
                                    Button("Accept stage") { workspace.acceptStage(run, path: path) }
                                    if path.delivery == nil {
                                        Button("Retry stage") { workspace.retryStage(run, path: path) }
                                    }
                                }
                            } else if path.delivery?.phase == .confirmation {
                                Text("Review the diff and confirm the merge in Code review.")
                            } else if run.ready(path.id) {
                                Button(path.blocked == nil ? "Run stage" : "Retry stage") {
                                    workspace.advanceCascade(root: run.root, task: path.id, approved: true)
                                }
                            } else if path.token != nil { ProgressView().controlSize(.small) }
                            else { Text("Waiting for parallel branches") }
                        }
                        if path.pendingAnswer == nil && !path.feedback.isEmpty {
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
                            Text(verbatim: path.title + " · @" + (item.worker ?? path.steps[item.index].agent))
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
        case .awaitingAcceptance: "Awaiting acceptance"
        case .deliveryProgress: "Delivery in progress"
        case .passed: "Passed"
        case .fix: "Changes requested"
        case .blocked: "Blocked"
        case .limit: "Fix limit reached"
        case .interrupted: "Interrupted. Check previous actions before retrying."
        case .invalid: "Missing or invalid stage result"
        }
    }
}

private extension CascadeSheet {
    func delivery(_ lead: String) -> CascadePlan.Step {
        var step = CascadePlan.Step("dev", String(localized: "Open a PR or MR, review CI and allow up to two fixes. You confirm the merge. Then check release and deployment status without publishing."))
        step.deliveryLead = lead
        return step
    }

    var presets: [CascadePlan] {
        let design = CascadePlan.Step("architect", String(localized: "Propose a solution and identify risks."))
        let dev = CascadePlan.Step("dev", String(localized: "Implement the agreed changes and run tests."))
        let review = CascadePlan.Step("review", String(localized: "Review the diff, tests and remaining risks."))
        var items: [CascadePlan] = [
            .init(name: String(localized: "Develop and review"), main: [dev, review]),
            .init(name: String(localized: "Design, develop and review"), main: [design, dev, review]),
            .init(name: String(localized: "Fix a bug"), main: [
                .init("dev", String(localized: "Reproduce the issue and add a failing regression test.")), dev, review]),
            .init(name: String(localized: "Investigate an incident"), main: [
                .init("devops", String(localized: "Collect logs and metrics without changing the environment.")),
                .init("architect", String(localized: "Identify the cause and propose a fix."))]),
            .init(name: String(localized: "Interface development"), main: [
                .init("designer", String(localized: "Implement the interface and check it against the design.")), dev, review]),
            .init(name: String(localized: "Prepare a release"), main: [review,
                .init(workspace.leadID ?? "lead", String(localized: "Draft release notes and a rollback plan without publishing."))])
        ]
        if let lead = workspace.leadID {
            items.append(.init(name: String(localized: "Develop, review and track release…"), main: [delivery(lead)]))
        }
        if let data = UserDefaults.standard.data(forKey: "ProjectWorkflow." + workspace.project.id.uuidString),
           let old = try? JSONDecoder().decode(TaskWorkflow.self, from: data), !old.stages.isEmpty {
            items.append(.init(name: String(localized: "Use project template"), main: old.stages.map {
                var stage = CascadePlan.Step($0.agent, $0.instructions)
                stage.confirm = true
                stage.acceptResult = true
                return stage
            }))
        }
        return items
    }
}
