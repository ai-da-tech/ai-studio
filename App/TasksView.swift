import AgentKit
import Store
import StudioArt
import SwiftUI

/// The project's tasks: the list by status on the left, the chosen task on the right — its history with
/// the agents, who has it now, and the dialog to give it work or hand it on.
struct TasksView: View {
    let workspace: TaskWorkspace
    @Binding var selection: ProjectTask.ID?
    @State private var creating = false

    var body: some View {
        HStack(spacing: 0) {
            TaskList(workspace: workspace, selection: $selection) { creating = true }
                .frame(width: 270)
            Rectangle().fill(StudioColor.hairline).frame(width: 1)
            if let id = selection, let task = workspace.task(id) {
                TaskDetail(task: task, workspace: workspace)
                    .id(task.id)
            } else {
                NoTaskChosen(hasTasks: !workspace.tasks.isEmpty) { creating = true }
            }
        }
        .sheet(isPresented: $creating) {
            NewTaskSheet { title, details in
                creating = false
                if let title, let task = workspace.create(title: title, details: details) {
                    selection = task.id
                }
            }
        }
        .onChange(of: workspace.tasks) {
            if let id = selection, workspace.task(id) == nil { selection = nil }
        }
    }
}

// MARK: The list

private struct TaskList: View {
    let workspace: TaskWorkspace
    @Binding var selection: ProjectTask.ID?
    let create: () -> Void

    /// What needs the user first, finished last.
    private static let order: [TaskStatus] = [.waiting, .review, .running, .queued, .done]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tasks")
                    .font(.headline)
                Text(verbatim: "\(workspace.tasks.count)")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(action: create) {
                    Label("New Task", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .help("New Task (⇧⌘N)")
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            List(selection: $selection) {
                ForEach(Self.order, id: \.self) { status in
                    let tasks = workspace.tasks.filter { $0.status == status }
                    if !tasks.isEmpty {
                        Section {
                            ForEach(tasks) { task in
                                TaskRow(task: task)
                                    .tag(task.id)
                                    .contextMenu {
                                        Menu("Status") {
                                            ForEach(TaskStatus.allCases, id: \.self) { status in
                                                Button(status.title) { workspace.setStatus(status, of: task) }
                                            }
                                        }
                                        Divider()
                                        Button("Delete Task", role: .destructive) { workspace.remove(task) }
                                    }
                            }
                        } header: {
                            Text(status.title)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            if let error = workspace.errorMessage {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .padding(10)
            }
        }
    }
}

private struct TaskRow: View {
    let task: ProjectTask

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusDot(status: task.status)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: task.title)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if let assignee = task.assignee {
                        Text(verbatim: "@\(assignee)")
                    }
                    if case .mcp(let server, _) = task.source {
                        Text(verbatim: server)
                    }
                    Text(task.updatedAt, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

/// A task's status as a small coloured dot.
struct StatusDot: View {
    let status: TaskStatus

    var body: some View {
        Circle()
            .fill(status.color)
            .frame(width: 8, height: 8)
            .overlay {
                if status == .queued { Circle().strokeBorder(.secondary, lineWidth: 1) }
            }
            .accessibilityLabel(Text(status.title))
    }
}

extension TaskStatus {
    var title: LocalizedStringKey {
        switch self {
        case .queued: "Queued"
        case .running: "Running"
        case .waiting: "Waiting for You"
        case .review: "Review"
        case .done: "Done"
        }
    }

    var color: Color {
        switch self {
        case .queued: .clear
        case .running: StudioColor.accent
        case .waiting: StudioColor.waiting
        case .review: StudioColor.spark
        case .done: StudioColor.success
        }
    }
}

// MARK: One task

private struct TaskDetail: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @State private var handingOffTo: AgentProfile?
    @State private var editing = false

    private var session: AgentSession { workspace.session(for: task) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ChatView(session: session, agents: workspace.agents, showsFinishedTurns: false, send: { workspace.ask($0, about: task) }) {
                TaskTimeline(task: task, entries: workspace.entries[task.id] ?? [])
            }
        }
        .onAppear { workspace.watchEntries(of: task.id) }
        .onChange(of: session.approval == nil) { _, answered in workspace.approvalChanged(!answered, for: task) }
        .sheet(item: $handingOffTo) { agent in
            HandOffSheet(task: task, agent: agent) { note in
                handingOffTo = nil
                if let note { workspace.handOff(task, to: agent, note: note) }
            }
        }
        .sheet(isPresented: $editing) {
            NewTaskSheet(title: task.title, details: task.details, isEditing: true) { title, details in
                editing = false
                if let title { workspace.rename(task, to: title, details: details) }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            StatusDot(status: task.status)
            Text(verbatim: task.title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Menu {
                ForEach(TaskStatus.allCases, id: \.self) { status in
                    Button(status.title) { workspace.setStatus(status, of: task) }
                }
            } label: {
                Text(task.status.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Menu {
                ForEach(workspace.agents.filter { $0.id != task.assignee }) { agent in
                    Button {
                        handingOffTo = agent
                    } label: {
                        Text(verbatim: "@\(agent.id)")
                        Text(AgentsSection.summary(agent.id))
                    }
                }
            } label: {
                Label(task.assignee.map { "@\($0)" } ?? String(localized: "Give to…"), systemImage: "arrow.triangle.turn.up.right.circle")
            }
            .fixedSize()
            .disabled(session.isRunning)
            .help("Hand the task with its history to another agent")
            Button("Edit…") { editing = true }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}

/// What happened on the task, as kept: the description, each agent's turn, hand-offs and status changes.
private struct TaskTimeline: View {
    let task: ProjectTask
    let entries: [TaskEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: task.title)
                    .font(.title3.weight(.semibold))
                if !task.details.isEmpty {
                    Text(verbatim: task.details)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if entries.isEmpty {
                    Text("Give the task to an agent: write to it below, or pick one with “Give to…”.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                }
            }
            ForEach(entries) { entry in
                switch entry.kind {
                case .turn(let agent, let prompt, let answer, let steps, let error):
                    KeptTurn(agent: agent, prompt: prompt, answer: answer, steps: steps, error: error)
                case .handOff(let from, let to, let note):
                    EventLine {
                        if let from {
                            Text(verbatim: "@\(from) → @\(to)")
                        } else {
                            Text("Given to \(Text(verbatim: "@" + to))")
                        }
                        if !note.isEmpty {
                            Text(verbatim: "· \(note)").lineLimit(2)
                        }
                    }
                case .status(let status):
                    EventLine {
                        StatusDot(status: status)
                        Text(status.title)
                    }
                }
            }
        }
    }
}

private struct KeptTurn: View {
    let agent: String
    let prompt: String
    let answer: String
    let steps: [String]
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: prompt)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 80)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HaloMark().frame(width: 16, height: 16)
                    Text(verbatim: "@\(agent)").font(.callout.weight(.semibold))
                }
                if !steps.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                            Label { Text(verbatim: step).lineLimit(1).truncationMode(.middle) } icon: {
                                Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
                            }
                        }
                    }
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                if !answer.isEmpty {
                    Text(verbatim: answer)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                }
                if let error {
                    Text(verbatim: error)
                        .font(.callout)
                        .foregroundStyle(StudioColor.failure)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

/// A hand-off or a status change: one quiet line between turns.
private struct EventLine<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(spacing: 6) { content() }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
        }
    }
}

private struct NoTaskChosen: View {
    let hasTasks: Bool
    let create: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HaloMark().frame(width: 44, height: 44)
            Text(hasTasks ? "Pick a task" : "No tasks yet")
                .font(.title3.weight(.semibold))
            Text("A task goes from agent to agent with everything done on it: @dev writes, @review checks, you accept.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            Button("New Task", action: create)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Sheets

/// A new task, or an edited one: its title and what it is about.
private struct NewTaskSheet: View {
    @State var title = ""
    @State var details = ""
    var isEditing = false
    let finish: (String?, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: isEditing ? "Edit Task" : "New Task", subtitle: "What should be done; agents get it with everything done on it so far")
            Divider()
            Form {
                TextField("Title", text: $title, prompt: Text("Cancel stops the whole process group"))
                VStack(alignment: .leading, spacing: 6) {
                    Text("Details")
                    TextEditor(text: $details)
                        .font(.body)
                        .frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil, "") }
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Create Task") { finish(title, details) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 400)
    }
}

/// Handing the task to another agent, with a note on what to do next.
private struct HandOffSheet: View {
    let task: ProjectTask
    let agent: AgentProfile
    let finish: (String?) -> Void
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                    .font(.title2)
                    .foregroundStyle(StudioColor.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Give “\(task.title)” to \(Text(verbatim: "@" + agent.id))")
                        .font(.headline)
                    Text("It gets the task with everything done on it so far.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            TextField("What to do next", text: $note, prompt: Text("Check the diff and point at risky lines"), axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Give to \(Text(verbatim: "@" + agent.id))") { finish(note) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
