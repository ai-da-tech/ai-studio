import AgentKit
import Environments
import Store
import SwiftUI

struct TaskWorkflowSheet: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var flow: TaskWorkflow
    @AppStorage private var saved: Data

    init(task: ProjectTask, workspace: TaskWorkspace) {
        self.task = task
        self.workspace = workspace
        let key = "TaskWorkflow." + task.id.uuidString
        _saved = AppStorage(wrappedValue: Data(), key)
        _flow = State(initialValue: UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode(TaskWorkflow.self, from: $0)
        } ?? TaskWorkflow())
    }

    private var entries: [TaskEntry] { workspace.entries[task.id] ?? [] }
    private var busy: Bool { workspace.cascade(for: task.id)?.active == true || workspace.branchActivity[task.id]?.working == true }
    private var agents: [String] { workspace.agents.map(\.id) }

    var body: some View {
        if flow.current != nil && workspace.cascade(for: task.id)?.active != true {
            legacy
        } else {
            CascadeSheet(workspace: workspace, task: task)
        }
    }

    // Only unfinished workflows created before cascades still use the original answer matching.
    private var legacy: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Task workflow").font(.title2.bold())
            Text(verbatim: task.title).foregroundStyle(.secondary).lineLimit(2)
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
