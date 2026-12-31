import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import TaskSources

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

extension KanbanSettings.Activity.Indicator {
    var title: LocalizedStringKey {
        switch self {
        case .working: "An agent is working"
        case .approval: "Waiting for your approval"
        case .failed: "Agent stopped with an error"
        case .finished: "Waiting for You"
        case .status(let status): status.title
        }
    }

    var tint: Color {
        switch self {
        case .working: StudioColor.accent
        case .approval: .yellow
        case .failed: .orange
        case .finished: StudioColor.waiting
        case .status(let status): status.color
        }
    }
}

struct TaskActivityDot: View {
    let indicator: KanbanSettings.Activity.Indicator

    var body: some View {
        Group {
            switch indicator {
            case .approval(let request):
                Image(systemName: "hand.raised.fill").help(Text(verbatim: request))
            case .failed: Image(systemName: "exclamationmark.triangle.fill")
            case .finished: Image(systemName: "checkmark.circle.fill")
            case .working: Circle().background { PulseRing(color: StudioColor.accent) }
            case .status(let status): StatusDot(status: status)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(indicator.tint)
        .frame(width: 8, height: 8)
        .accessibilityLabel(Text(indicator.title))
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

/// A task: its history with the agents, who has it now, and the dialog to give it work or hand it on.
struct TaskDetail: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    /// Opens another task of the project, such as a subtask.
    var open: (ProjectTask.ID) -> Void = { _ in }
    /// Whether the task's panel — who took part, what it spent — stands at the right (Tasks | Code, ⌥⌘0).
    var showsPanel = false
    var collapseChat: (() -> Void)?
    var closeChat: (() -> Void)?
    @State private var ratesAnswers = false
    @State private var selectingConversation = false
    @State private var workflowOpen = false
    @State private var cascadeOpen = false
    @State private var knowledgeOpen = false
    @State private var addingSubtask = false
    /// Why creating the task in a tracker failed.
    @State private var handingOffTo: AgentProfile?
    @State private var editing = false
    @State private var renaming: ProjectTask?
    /// The Commit & Pull Request window, and whether "Done" opened it.
    @State private var publishing: Bool?
    /// The Report to the Tracker window, and whether "Done" opened it.
    @State private var reporting: ReportMode?
    @State private var reportSelection: String?

    /// Why the Report to the Tracker window opened.
    private enum ReportMode { case asked, done, reopening }

    /// The Create in Tracker window.
    @State private var creatingInTracker = false
    @State private var passingOn = false

    private var session: AgentSession { workspace.session(for: task) }
    private var preview: PreviewModel { PreviewPanels.model(for: workspace.project) }

    var body: some View {
        VStack(spacing: 0) {
            header
                .studioGlassBar()
                .padding(.bottom, 4)
            SubtaskRequests(root: task.id, workspace: workspace, open: open).id(task.id)
            RememberedSplit(storageKey: "TaskPanelShare", minLeading: 420, minTrailing: 260, defaultFraction: 0.75, panel: .trailing, hidesTrailing: !showsPanel) {
                conversation.id(task.id)
                    .environment(\.selectTaskConversation, $selectingConversation)
                    .environment(\.answerRoots, workspace.project.environment.kind == .local
                        ? workspace.folders(for: task.id).map { URL(filePath: $0, directoryHint: .isDirectory) } : [])
            } trailing: {
                if showsPanel { TaskPanel(task: task, workspace: workspace).id(task.id) }
            }
        }
        .onChange(of: task.id, initial: true) { previous, id in
            if previous != id {
                ratesAnswers = false
                selectingConversation = false
                workflowOpen = false
                cascadeOpen = false
                knowledgeOpen = false
                addingSubtask = false
                handingOffTo = nil
                editing = false
                renaming = nil
                publishing = nil
                reporting = nil
                reportSelection = nil
                creatingInTracker = false
                passingOn = false
            }
            workspace.shownTask = id
            workspace.looked(at: id)
        }
        .onDisappear { if workspace.shownTask == task.id { workspace.shownTask = nil } }
        .task(id: task.id) { await workspace.watchEntries(of: task.id) }
        .onAppear {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.bool(forKey: "StudioTestTaskModes") {
                Task { await workspace.exerciseTaskModes(task) }
            }
            if UserDefaults.standard.bool(forKey: "StudioDemo"), UserDefaults.standard.bool(forKey: "StudioTestCascade") {
                Task { await workspace.exerciseCascade() }
            }
            // `-StudioPublish YES` opens the Commit & Pull Request window, for screenshots.
            if UserDefaults.standard.bool(forKey: "StudioPublish") { publishing = false }
            // `-StudioReport YES` opens the Report to the Tracker window.
            if UserDefaults.standard.bool(forKey: "StudioReport") { reporting = .asked }
            // `-StudioCreateInTracker YES` opens the Create in Tracker window.
            if UserDefaults.standard.string(forKey: "StudioCreateInTracker") != nil { creatingInTracker = true }
            // `-StudioRenderSpend <file>` draws the full task report into a PNG, including the rows beyond
            // the visible part of the window.
            if let file = UserDefaults.standard.string(forKey: "StudioRenderSpend") {
                let renderer = ImageRenderer(content: TaskSpendDetail(workspace: workspace, task: task)
                    .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark))
                renderer.scale = 2
                if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(filePath: file))
                }
            }
            // `-StudioAgentMap YES` opens the agent map with made-up helpers.
            if UserDefaults.standard.bool(forKey: "StudioAgentMap") { session.showDemoHelpers(); session.showsAgents = true }
            // `-StudioSheet approvalPanel` asks for app_ui and shows the question in its own window, as its notification does.
            if DebugSheet.wants("approvalPanel") {
                let spec = ToolSpec(name: "app_ui", description: "", risk: .read, alwaysAsks: true, grantable: true)
                let call = ToolCall(id: "demo", name: "app_ui", arguments: .object(["app": .string("AI Studio")]))
                Task { _ = await session.decide(call, spec: spec) }
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    ApprovalPanel.show(session, task: task.id, title: task.title)
                }
            }
            // `-StudioPassOn YES` opens Pass to Another Project.
            if UserDefaults.standard.bool(forKey: "StudioPassOn") { passingOn = true }
            // `-StudioSheet handOff|subtask|editTask` opens Hand Off to the first other agent, Add Subtask or Edit.
            if DebugSheet.wants("handOff") { handingOffTo = workspace.agents.first { $0.id != task.assignee } }
            if DebugSheet.wants("subtask") { addingSubtask = true }
            if DebugSheet.wants("feedback") { ratesAnswers = true }
            if DebugSheet.wants("workflow") { workflowOpen = true }
            if DebugSheet.wants("knowledge") { knowledgeOpen = true }
            if DebugSheet.wants("editTask") { editing = true }
            // `-StudioTaskAsk <text>` asks it in the task opened, for watching a real run, in the mode
            // `-StudioTaskAskMode <manual|acceptEdits|plan|auto>` when given; `-StudioTaskMap <seconds>` opens the
            // agent map that long after.
            if let text = UserDefaults.standard.string(forKey: "StudioTaskAsk") {
                if let mode = UserDefaults.standard.string(forKey: "StudioTaskAskMode").flatMap(AgentMode.init) { session.mode = mode }
                Task { try? await Task.sleep(for: .seconds(2)); workspace.ask(text, about: task) }
            }
            let mapAfter = UserDefaults.standard.integer(forKey: "StudioTaskMap")
            if mapAfter > 0 { Task { try? await Task.sleep(for: .seconds(mapAfter)); session.showsAgents = true } }
            #endif
        }
        .sheet(isPresented: $selectingConversation) { TaskConversationSelection(text: conversationText()) }
        .sheet(isPresented: $ratesAnswers) { AnswerFeedbackSheet(task: task, workspace: workspace) }
        .sheet(isPresented: $cascadeOpen) { CascadeSheet(workspace: workspace, task: task) }
        .sheet(isPresented: $workflowOpen) { TaskWorkflowSheet(task: task, workspace: workspace) }
        .sheet(isPresented: $knowledgeOpen) { TaskKnowledgeSheet(task: task, workspace: workspace) }
        .sheet(item: $handingOffTo) { agent in
            HandOffSheet(task: task, agent: agent) { note in
                handingOffTo = nil
                if let note { workspace.handOff(task, to: agent, note: note) }
            }
        }
        .sheet(isPresented: Binding(get: { publishing != nil }, set: { if !$0 { publishing = nil } })) {
            PublishSheet(task: task, workspace: workspace, marksDone: publishing == true) {
                let fromDone = publishing == true
                publishing = nil
                // "Done" goes on to the tracker once the changes are out, when the source answers back.
                if fromDone, reportsOnDone { Task { try? await Task.sleep(for: .milliseconds(350)); reporting = .done } }
            }
        }
        .sheet(isPresented: Binding(get: { reporting != nil }, set: { if !$0 { reporting = nil } })) {
            ReportSheet(task: task, workspace: workspace, marksDone: reporting == .done, reopening: reporting == .reopening, selection: reportSelection) {
                reporting = nil
                reportSelection = nil
            }
        }
        .sheet(isPresented: $creatingInTracker) {
            CreateInTrackerSheet(task: task, workspace: workspace) { creatingInTracker = false }
        }
        .sheet(isPresented: $passingOn) {
            PassToProjectSheet(task: task, workspace: workspace) { passingOn = false }
        }
        .sheet(isPresented: $addingSubtask) {
            NewTaskSheet(projectName: workspace.project.name, parentTitle: task.title) { title, details, files in
                if let title {
                    guard let subtask = workspace.create(title: title, details: details, parent: task.id, files: files) else { return }
                    open(subtask.id)
                }
                addingSubtask = false
            }
        }
        .renamingTask($renaming, in: workspace)
        .sheet(isPresented: $editing) {
            NewTaskSheet(projectName: workspace.project.name, parentTitle: task.parentID.flatMap { workspace.task($0)?.title },
                         title: task.title, details: task.details, attachments: TaskAttachments.files(of: task.id), isEditing: true) { title, details, files in
                if let title {
                    guard let store = workspace.store, TaskAttachments.set(files, of: task.id, commit: {
                        try store.rename(task.id, title: title.trimmingCharacters(in: .whitespacesAndNewlines), details: details)
                    }) else { return }
                }
                editing = false
            }
        }
    }

    private func localRecap(_ request: TaskRecap) -> ChatCommandNote? {
        let current = workspace.task(task.id) ?? task
        if request == .status { return .recap(current.title, current.status, "") }
        let entries = workspace.entries[task.id] ?? (try? workspace.store?.entries(of: task.id)) ?? []
        let answers = entries.reversed().lazy.compactMap { entry -> String? in
            guard case .turn(let agent, _, let answer, _, let error, _) = entry.kind else { return nil }
            let text = (error ?? answer).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : "@" + agent + " · " + text
        }.prefix(3)
        guard !answers.isEmpty else { return nil }
        return .recap(current.title, current.status, TaskRecap.excerpts(Array(answers.reversed())))
    }

    /// The task's conversation, under its history.
    private var conversation: some View {
        let comments = laterComments
        let children = workspace.subtasks(of: task.id)
        return ChatView(session: session, agents: workspace.agents, send: { workspace.ask($0, files: $1, about: task) },
                 startSubtask: { workspace.startSubtask($0, files: $1, of: task) },
                 subtasks: children.map { subtask in
                     AgentMapTask(id: subtask.id, title: subtask.title, agent: subtask.assignee, status: subtask.status.title,
                                  color: subtask.status == .done ? StudioColor.success : subtask.status.color, isDone: subtask.status == .done)
                 }, openTask: open, commands: ChatCommandContext(spend: { [workspace, task] in workspace.spend(of: task.id) }, recap: localRecap), preview: preview,
                 afterTurn: { start, end in self.comments(comments, from: start, until: end) }) {
            // A turn answered in this session stays where it was drawn, not swapped for its kept entry.
            let live = session.completedKeys
            TaskTimeline(task: task, entries: TaskTimeline.timeline(workspace.entries[task.id] ?? [], live: live, since: session.firstQuestionAt),
                         subtasks: children, parent: task.parentID.flatMap(workspace.task), open: open, workspace: workspace,
                         tracker: tracker) { addingSubtask = true }
                .equatable()
        }
    }

    /// The tracker the task came from, by name: a comment says it was written in Jira.
    private var tracker: String? { workspace.origin(of: task)?.source.trackerName }

    /// The tracker's comments that came after this conversation began: they go under the turn they followed, at
    /// the bottom as they arrive, not into the history above the conversation (the user, 2026-12-16).
    private var laterComments: [TaskEntry] {
        guard let start = session.firstQuestionAt else { return [] }
        return (workspace.entries[task.id] ?? []).filter { entry in
            guard case .trackerComment = entry.kind else { return false }
            return entry.at >= start
        }
    }

    /// The comments that came after the turn and before the next one.
    private func comments(_ entries: [TaskEntry], from start: Date, until next: Date?) -> AnyView? {
        guard !entries.isEmpty else { return nil }
        let shown = entries.drop(while: { $0.at < start }).prefix { entry in next.map { entry.at < $0 } ?? true }
        guard !shown.isEmpty else { return nil }
        return AnyView(VStack(alignment: .leading, spacing: 22) {
            ForEach(shown) { entry in
                if case .trackerComment(_, let author, let text) = entry.kind {
                    TrackerCommentRow(author: author, text: text, at: entry.at, task: task.id, tracker: tracker)
                }
            }
        })
    }

    /// A finished task back in work offers to reopen its item where the tracker was told it was done.
    private func changeStatus(to status: TaskStatus) {
        let wasDone = task.status == .done
        workspace.setStatus(status, of: task)
        let toldDone = (workspace.entries[task.id] ?? []).contains { if case .reported(_, _?) = $0.kind { true } else { false } }
        if wasDone, status != .done, reportsOnDone, toldDone { reporting = .reopening }
    }

    /// Whether the task's source answers its tracker on "Done".
    private var reportsOnDone: Bool {
        guard workspace.canReport(task), let origin = workspace.origin(of: task) else { return false }
        return ReportsBack.isOn(for: origin.source.id)
    }

    private var trackerKey: String? {
        if case .mcp(_, let reference) = task.source {
            return reference.isEmpty ? nil : reference
        }
        guard let key = task.source.label, !key.isEmpty, key != "CI" else { return nil }
        return key
    }

    @ViewBuilder private var keyChip: some View {
        if let key = trackerKey {
            TaskKeyChip(key: key, title: task.title, url: task.source.url)
                .id(key)
                .layoutPriority(1)
        }
    }

    private var taskTitle: some View {
        Text(verbatim: task.title)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(minWidth: 48, idealWidth: 120, maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: task.title))
            .textSelection(.enabled)
    }

    @ViewBuilder private var closeButton: some View {
        if let collapseChat {
            Button(action: collapseChat) { Image(systemName: "minus").toolbarIcon() }
                .buttonStyle(.borderless)
                .help("Collapse task chat (⌃⌘0)")
                .accessibilityLabel("Collapse task chat (⌃⌘0)")
        }
        if let closeChat {
            Button(action: closeChat) { Image(systemName: "xmark").toolbarIcon() }
                .buttonStyle(.borderless)
                .help("Close the task’s chat")
                .accessibilityLabel("Close the task’s chat")
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(full: true).frame(height: 40)
            headerRow(full: false).frame(height: 40)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    keyChip
                    taskTitle
                    PreviewToggle(preview: preview)
                    agentMapButton
                    cascadeButton
                    closeButton
                }
                .buttonStyle(.borderless)
                compactHeader
            }
            .padding(.vertical, 8)
        }
        .padding(.horizontal, 16)
    }

    private func headerRow(full: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            statusMenu
            assigneeMenu
            keyChip
            taskTitle
            if full {
                if case .passed(_, let fromTask) = task.source, let from = workspace.hub?.lookUp(fromTask) {
                    Label {
                        Text("From \(Text(verbatim: from.project.name).fontWeight(.semibold))")
                    } icon: {
                        Image(systemName: "arrow.right.to.line")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(Text(verbatim: "\(from.project.name): \(from.task.title) — \(from.task.status.title)"))
                }
            }
            if full { TaskSpendChip(workspace: workspace, task: task, showsCount: !showsPanel) }
            ControlGroupBox {
                PreviewToggle(preview: preview)
                agentMapButton
                cascadeButton
                if session.canCompact {
                    Button { session.compact() } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                        .help("Compact the conversation: sum up the earlier turns so the next ones read less")
                        .accessibilityLabel("Compact the conversation")
                }
                if workspace.canReport(task) {
                    Button { report() } label: { Image(systemName: "arrowshape.turn.up.left") }
                        .help("Report to the Tracker… — select text in the conversation first to send only it")
                        .accessibilityLabel("Report to the Tracker…")
                }
                if workspace.publishPlace != nil {
                    Button { publishing = false } label: { Image(systemName: "arrow.triangle.pull") }
                        .help("Commit & Pull Request…")
                        .accessibilityLabel("Commit & Pull Request…")
                }
                if task.status != .done {
                    // In words where there is room: done is the user's to set (2026-12-16), and among the icons it
                    // was hard to tell (an audit, 2026-12-16).
                    Button { markDone() } label: {
                        if full { Label("Done", systemImage: "checkmark.circle").labelStyle(.titleAndIcon) } else { Image(systemName: "checkmark.circle") }
                    }
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .help("Mark done (⇧⌘↩)")
                        .accessibilityLabel("Mark done")
                }
                if let url = task.source.url {
                    Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                        .help(Text(verbatim: url.absoluteString))
                        .accessibilityLabel("Open where it came from")
                }
                moreMenu(withActions: false)
            }
            closeButton
        }
    }

    /// Keep the status and assignee together below the title in a narrow split.
    private var compactHeader: some View {
        HStack(alignment: .center, spacing: 6) {
            statusMenu
            assigneeMenu
            Spacer(minLength: 0)
            moreMenu(withActions: true)
        }
    }

    private var statusMenu: some View {
        Menu {
            ForEach(TaskStatus.allCases, id: \.self) { status in
                Button(status.title) { changeStatus(to: status) }
            }
        } label: {
            StatusPill(status: task.status)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Change the status")
    }

    @ViewBuilder private var assigneeMenu: some View {
        let alternatives = workspace.agents.filter { $0.id != task.assignee }
        if alternatives.isEmpty, let assignee = task.assignee {
            AgentChip(agentID: assignee, selectable: false)
        } else {
            handOffMenu(alternatives)
        }
    }

    private func handOffMenu(_ alternatives: [AgentProfile]) -> some View {
        Menu {
            let load = GoalOverview.loadByAgent(workspace.tasks)
            ForEach(alternatives) { agent in
                Button {
                    handingOffTo = agent
                } label: {
                    Text(verbatim: "@\(agent.id) · " + String(localized: "Running tasks") + " " + load[agent.id, default: 0].formatted())
                    if let member = workspace.project.team.first(where: { $0.handle == agent.id }) {
                        Text(verbatim: member.role).lineLimit(1)
                    } else if StudioAgents.own.contains(where: { $0.id == agent.id }) {
                        Text(AgentsSection.summary(agent.id))
                    } else {
                        Text(verbatim: agent.displayName)
                    }
                }
            }
        } label: {
            if let assignee = task.assignee {
                AgentChip(agentID: assignee)
            } else {
                Label("Give to…", systemImage: "arrow.turn.up.right")
                    .font(.callout)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .disabled(session.isRunning)
        .help("Hand the task with its history to another agent")
    }

    @ViewBuilder private var cascadeButton: some View {
        if let run = workspace.cascade(for: task.id), run.active {
            Button { cascadeOpen = true } label: {
                Image(systemName: run.paths.contains { $0.blocked != nil } ? "exclamationmark.triangle.fill" : "arrow.triangle.branch")
            }.help("Task cascade")
        }
    }

    private var agentMapButton: some View {
        Button { withAnimation(.snappy) { session.showsAgents.toggle() } } label: {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .overlay(alignment: .topTrailing) {
                    if session.helpers.contains(where: \.isRunning) {
                        Circle().fill(StudioColor.success).frame(width: 5, height: 5).offset(x: 3, y: -2)
                    }
                }
        }
        .help("Agent Map: the subagents and colleagues at work on the task, and its subtasks")
        .accessibilityLabel("Agent Map")
    }

    /// What's selected in the conversation goes alone.
    private func report() {
        reportSelection = SelectedText.grab()
        reporting = .asked
    }

    /// A project that publishes on Done asks first; nothing goes out unconfirmed.
    private func markDone() {
        if PublishOnDone.isOn(for: workspace.project.id), workspace.publishPlace != nil {
            publishing = true
        } else if reportsOnDone {
            reporting = .done
        } else {
            workspace.setStatus(.done, of: task)
        }
    }

    private func conversationText() -> String {
        let live = session.turns.map { turn in
            let prompt = turn.added.kept(with: turn.question)
            return TaskEntry(taskID: task.id, kind: .turn(agentID: turn.agentID, prompt: prompt,
                answer: turn.transcript.text, steps: [], error: turn.errorMessage), at: turn.asked)
        }
        return task.conversationText(entries: workspace.entries[task.id] ?? [], live: live)
    }

    private func moreMenu(withActions: Bool) -> some View {
        Menu {
            Button("Select Entire Conversation", systemImage: "text.cursor") { selectingConversation = true }
            Button("Copy Entire Conversation", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(conversationText(), forType: .string)
            }
            Divider()
            if withActions {
                if session.canCompact {
                    Button("Compact the Conversation", systemImage: "arrow.down.right.and.arrow.up.left") { session.compact() }
                }
                if workspace.canReport(task) {
                    Button("Report to the Tracker…", systemImage: "arrowshape.turn.up.left") { report() }
                }
                if workspace.publishPlace != nil {
                    Button("Commit & Pull Request…", systemImage: "arrow.triangle.pull") { publishing = false }
                }
                if task.status != .done {
                    Button("Mark Done", systemImage: "checkmark.circle") { markDone() }
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                }
                if let url = task.source.url {
                    Button("Open Where It Came From", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                }
                Divider()
            }
            if !showsPanel {
                Button("Rate answers", systemImage: "checkmark.bubble") { ratesAnswers = true }
                Button("Project memory", systemImage: "books.vertical") { knowledgeOpen = true }
            }
            if task.parentID == nil || workspace.cascade(for: task.id) != nil ||
                UserDefaults.standard.data(forKey: "TaskWorkflow." + task.id.uuidString) != nil {
                Button("Task cascade", systemImage: "point.3.connected.trianglepath.dotted") { workflowOpen = true }
            }
            Divider()
            Button("Rename…", systemImage: "character.cursor.ibeam") { renaming = task }
            Button("Edit…", systemImage: "pencil") { editing = true }
            Button("Add Subtask…", systemImage: "list.bullet.indent") { addingSubtask = true }
            if case .user = task.source, !workspace.creatingSources.isEmpty {
                Button("Create in Tracker…", systemImage: "arrow.up.forward.square") { creatingInTracker = true }
            }
            if workspace.hub?.projects(besides: workspace.project).isEmpty == false {
                Button("Pass to Another Project…", systemImage: "arrow.right.to.line") { passingOn = true }
            }
            Divider()
            Button("Delete Task", systemImage: "trash", role: .destructive) { workspace.remove(task) }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("More")
    }
}

/// Each agent's colour, from the JetBrains editor palette, so whose turn it is reads at a glance.
enum AgentLook {
    static func color(_ agentID: String) -> Color {
        switch agentID {
        case "lead": Color(red: 0.33, green: 0.54, blue: 0.97)
        case "dev": Color(red: 0.16, green: 0.67, blue: 0.72)
        case "review": Color(red: 0.81, green: 0.56, blue: 0.43)
        case "architect": Color(red: 0.61, green: 0.45, blue: 0.86)
        case "devops": Color(red: 0.36, green: 0.66, blue: 0.40)
        case "designer": Color(red: 0.86, green: 0.42, blue: 0.62)
        // The coding engines
        case "claude": Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex": Color(red: 0.20, green: 0.55, blue: 0.45)
        case "opencode": Color(red: 0.30, green: 0.34, blue: 0.40)
        case "kiro": Color(red: 0.52, green: 0.38, blue: 0.85)
        case "cursor": Color(red: 0.15, green: 0.17, blue: 0.22)
        default: Color(red: 0.55, green: 0.57, blue: 0.62)
        }
    }

    static func symbol(_ agentID: String) -> String {
        switch agentID {
        case "lead": "point.3.connected.trianglepath.dotted"
        case "dev": "chevron.left.forwardslash.chevron.right"
        case "review": "checkmark.seal"
        case "architect": "building.columns"
        case "devops": "server.rack"
        case "designer": "paintpalette"
        case "claude": "asterisk"
        case "codex": "terminal"
        case "opencode": "curlybraces"
        case "kiro": "bolt.fill"
        case "cursor": "cursorarrow.rays"
        default: "sparkle"
        }
    }
}

/// An agent's round mark: its symbol on its colour.
struct AgentAvatar: View {
    let agentID: String
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: AgentLook.symbol(agentID))
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(AgentLook.color(agentID), in: Circle())
            .accessibilityHidden(true)
    }
}

/// Who has the task: the agent's mark and handle.
struct AgentChip: View {
    let agentID: String
    var selectable = true

    var body: some View {
        HStack(spacing: 6) {
            AgentAvatar(agentID: agentID, size: 18)
            Text(verbatim: "@\(agentID)")
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if selectable {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

/// The dot carries the status colour on the shared toolbar.
struct StatusPill: View {
    let status: TaskStatus

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(status: status).accessibilityHidden(true)
            Text(status.title)
                .font(.callout.weight(.medium))
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// What happened on the task, as kept: the description, each agent's turn, hand-offs and status changes.
private struct TaskTimeline: View, Equatable {
    let task: ProjectTask
    let entries: [TaskEntry]
    var subtasks: [ProjectTask] = []
    /// The task this one is a subtask of.
    var parent: ProjectTask?
    var open: (ProjectTask.ID) -> Void = { _ in }
    /// Where checkpoints are brought back from; without it they aren't shown.
    var workspace: TaskWorkspace?
    /// The tracker the task came from, by name, for its comments.
    var tracker: String?
    var addSubtask: () -> Void = {}
    /// The task's files, read from disk when the task changes, not on every redraw.
    @State private var files: [URL] = []
    /// How many entries before the ones that fit are drawn too, on asking: a long task's whole history was laid out
    /// on every visit (the user, 2026-12-14), and twelve long answers still took over a second (2026-12-16).
    @State private var earlier = 0
    private static let page = 12
    /// About how much text the history draws when opened: the last entries up to it, one at least, twelve at most.
    private static let budget = 12_000

    /// How many of the last entries fit `budget`.
    static func fitting(_ entries: ArraySlice<TaskEntry>) -> Int {
        var size = 0
        var count = 0
        for entry in entries.reversed() {
            let next = weight(entry)
            // Keep the latest full reply when only short status updates follow it.
            if size > 1_000 && size + next > budget { break }
            size += next
            count += 1
            if count >= page { break }
        }
        return count
    }

    /// An entry's text, roughly: what laying it out costs.
    private static func weight(_ entry: TaskEntry) -> Int {
        switch entry.kind {
        case .turn(_, let prompt, let answer, let steps, let error, _):
            prompt.utf8.count + answer.utf8.count + steps.count * 40 + (error?.utf8.count ?? 0)
        case .trackerComment(_, _, let text): text.utf8.count
        default: 100
        }
    }

    /// Of statuses that follow one another with nothing between — Running, Waiting, Running as an agent asks and is
    /// answered — only the last is shown: the pairs flooded the history.
    static func timeline(_ entries: [TaskEntry], live: Set<ChatList.KeptKey>, since: Date?) -> [TaskEntry] {
        var kept: [TaskEntry] = []
        kept.reserveCapacity(entries.count)
        for entry in entries {
            switch entry.kind {
            case .turn(_, let prompt, let answer, _, _, _) where !live.isEmpty:
                if live.contains(ChatList.KeptKey(prompt: prompt, answer: answer)) { continue }
            case .trackerComment:
                if let since, entry.at >= since { continue }
            case .status:
                if case .status = kept.last?.kind { kept.removeLast() }
            default: break
            }
            kept.append(entry)
        }
        return kept
    }

    /// The entries drawn: those that fit, and the earlier ones asked for.
    private var shown: Int {
        min(entries.count, Self.fitting(entries[...]) + max(earlier, workspace?.sessions[task.id]?.earlierTaskEntries ?? 0))
    }

    /// Drawn again when the task or its history changes, not for each word an agent streams in the conversation
    /// under it: its closures are new on every redraw.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.task == rhs.task && lhs.entries == rhs.entries && lhs.subtasks == rhs.subtasks && lhs.parent == rhs.parent && lhs.workspace === rhs.workspace
                && lhs.tracker == rhs.tracker
        }
    }

    var body: some View {
        content
            // Editing attachments updates the task without adding a history entry.
            .task(id: "\(task.id)-\(task.updatedAt.timeIntervalSinceReferenceDate)-\(entries.count)") {
                let id = task.id
                let attachments = await Task.detached(priority: .utility) { TaskAttachments.files(of: id) }.value
                guard !Task.isCancelled else { return }
                files = attachments
            }
            // Another task opens with what fits of its own history.
            .onChange(of: task.id) { earlier = 0 }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                if !task.details.isEmpty && task.details != task.title {
                    // Trackers and agents write Markdown: headings, tables, code and links drawn as such.
                    MarkdownText(text: task.details)
                        .foregroundStyle(.primary.opacity(0.85))
                        .padding(.top, 4)
                }
                if !files.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(files, id: \.self) { file in
                            AnswerAttachment(file: file) {
                                Label(file.lastPathComponent, systemImage: "paperclip").lineLimit(1)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .help(Text(verbatim: file.path(percentEncoded: false)))
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text("Created \(task.createdAt, format: .relative(presentation: .named))")
                    if case .mcp(let server, _) = task.source {
                        Text(verbatim: "· \(server)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                if let parent {
                    Button { open(parent.id) } label: {
                        Label { Text("Subtask of \(Text(verbatim: parent.title).fontWeight(.semibold))") } icon: { Image(systemName: "arrow.turn.left.up") }
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                if !subtasks.isEmpty {
                    let activity = workspace?.branchActivity ?? [:]
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Subtasks").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(verbatim: "\(subtasks.filter { $0.status == .done }.count)/\(subtasks.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                            Spacer()
                            Button("Add", systemImage: "plus", action: addSubtask).buttonStyle(.borderless).font(.caption)
                        }
                        .padding(.bottom, 4)
                        ForEach(subtasks) { subtask in
                            Button { open(subtask.id) } label: {
                                HStack(spacing: 8) {
                                    let branch = activity[subtask.id] ?? .init()
                                    TaskActivityDot(indicator: branch.indicator(for: subtask.status))
                                    Text(verbatim: subtask.title).lineLimit(1)
                                    if branch.news > 0 { TrackerNewsBadge(count: branch.news, compact: true) }
                                    Spacer()
                                    if let agent = subtask.assignee { Text(verbatim: "@\(agent)").font(.caption).foregroundStyle(.secondary) }
                                }
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(subtask.status == .done ? 0.55 : 1)
                        }
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.top, 6)
                }
                if entries.isEmpty {
                    Text("Give the task to an agent: write to it below, or pick one with “Give to…”.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.top, 6)
                }
            }
            .padding(.bottom, 4)
            if entries.count > shown {
                let nextPage = Self.fitting(entries.dropLast(shown))
                Button {
                    earlier = max(earlier, workspace?.sessions[task.id]?.earlierTaskEntries ?? 0) + nextPage
                    workspace?.sessions[task.id]?.earlierTaskEntries = earlier
                } label: {
                    Label("Show \(nextPage) Earlier of \(entries.count - shown)", systemImage: "chevron.up")
                }
                .buttonStyle(.link)
                .font(.callout)
                .frame(maxWidth: .infinity)
            }
            ForEach(entries.suffix(shown)) { entry in
                switch entry.kind {
                case .turn(let agent, let prompt, let answer, let steps, let error, let cost):
                    KeptTurn(agent: agent, prompt: prompt, answer: answer, steps: steps, error: error, cost: cost)
                case .handOff(let from, let to, let note):
                    EventRow(symbol: "arrow.turn.down.right", tint: AgentLook.color(to), at: entry.at) {
                        if let from {
                            Text("\(Text(verbatim: "@" + from).fontWeight(.semibold)) handed it to \(Text(verbatim: "@" + to).fontWeight(.semibold))")
                        } else {
                            Text("Given to \(Text(verbatim: "@" + to).fontWeight(.semibold))")
                        }
                    } note: {
                        note
                    }
                case .status(let status):
                    EventRow(symbol: "circle.fill", tint: status == .queued ? .secondary : status.color, at: entry.at) {
                        Text("Status: \(Text(status.title).fontWeight(.semibold))")
                    } note: {
                        ""
                    }
                case .reported(let tracker, let outcome):
                    EventRow(symbol: "arrowshape.turn.up.left", tint: StudioColor.accent, at: entry.at) {
                        if let outcome {
                            Text("Reported to \(Text(verbatim: tracker).fontWeight(.semibold)) and moved to \(Text(verbatim: outcome).fontWeight(.semibold))")
                        } else {
                            Text("Commented in \(Text(verbatim: tracker).fontWeight(.semibold))")
                        }
                    } note: {
                        ""
                    }
                case .movedInTracker(let tracker, let state):
                    EventRow(symbol: "arrow.right.circle", tint: StudioColor.accent, at: entry.at) {
                        Text("Moved to \(Text(verbatim: state).fontWeight(.semibold)) in \(Text(verbatim: tracker).fontWeight(.semibold))")
                    } note: {
                        ""
                    }
                case .trackerDidNotMove(let message):
                    EventRow(symbol: "exclamationmark.triangle", tint: StudioColor.waiting, at: entry.at) {
                        Text("The tracker’s item didn’t move")
                    } note: {
                        message
                    }
                case .createdInTracker(let tracker, let reference, let assignee):
                    EventRow(symbol: "arrow.up.forward.square", tint: StudioColor.accent, at: entry.at) {
                        if let assignee {
                            Text("Created in \(Text(verbatim: tracker).fontWeight(.semibold)) as \(Text(verbatim: reference).fontWeight(.semibold)), given to \(Text(verbatim: assignee).fontWeight(.semibold))")
                        } else {
                            Text("Created in \(Text(verbatim: tracker).fontWeight(.semibold)) as \(Text(verbatim: reference).fontWeight(.semibold))")
                        }
                    } note: {
                        ""
                    }
                case .closedInTracker(let tracker):
                    EventRow(symbol: "checkmark.circle.fill", tint: TaskStatus.done.color, at: entry.at) {
                        Text("Closed in \(Text(verbatim: tracker).fontWeight(.semibold)): \(Text(TaskStatus.done.title).fontWeight(.semibold))")
                    } note: {
                        ""
                    }
                case .closedWithGoal(let goal):
                    EventRow(symbol: "checkmark.circle.fill", tint: TaskStatus.done.color, at: entry.at) {
                        Text("Done with its main task \(Text(verbatim: goal).fontWeight(.semibold))")
                    } note: {
                        ""
                    }
                case .reopenedByComment(let tracker, let author, _):
                    EventRow(symbol: "arrow.uturn.backward.circle", tint: TaskStatus.queued.color, at: entry.at) {
                        Text("\(Text(verbatim: author.isEmpty ? String(localized: "Someone") : author).fontWeight(.semibold)) commented in \(Text(verbatim: tracker).fontWeight(.semibold)) after it was done: \(Text(TaskStatus.queued.title).fontWeight(.semibold))")
                    } note: {
                        ""
                    }
                case .checkpoint(let trees):
                    if let workspace {
                        CheckpointRow(trees: trees, at: entry.at, workspace: workspace)
                    }
                case .worktree(let branch, let folders):
                    EventRow(symbol: "arrow.triangle.branch", tint: .secondary, at: entry.at) {
                        if folders.isEmpty {
                            Text("Its own working copy was removed; the branch \(Text(verbatim: branch).fontWeight(.semibold)) keeps its commits")
                        } else {
                            Text("Works in its own copy on the branch \(Text(verbatim: branch).fontWeight(.semibold))")
                        }
                    } note: {
                        folders.values.sorted().joined(separator: "\n")
                    }
                case .trackerComment(_, let author, let text):
                    TrackerCommentRow(author: author, text: text, at: entry.at, task: task.id, tracker: tracker)
                case .passedOn(_, let project, let passed, let agent, let note, let by):
                    EventRow(symbol: "arrow.right.to.line", tint: AgentLook.color(agent), at: entry.at) {
                        HStack(spacing: 6) {
                            if let by {
                                Text("\(Text(verbatim: "@" + by).fontWeight(.semibold)) passed it on to \(Text(verbatim: "@" + agent).fontWeight(.semibold)) in \(Text(verbatim: project).fontWeight(.semibold))")
                            } else {
                                Text("Passed on to \(Text(verbatim: "@" + agent).fontWeight(.semibold)) in \(Text(verbatim: project).fontWeight(.semibold))")
                            }
                            if let status = workspace?.hub?.lookUp(passed)?.task.status {
                                StatusDot(status: status)
                                Text(status.title).foregroundStyle(.secondary)
                            }
                        }
                    } note: {
                        note
                    }
                case .published(let branch, let commit, let pullRequest):
                    EventRow(symbol: "arrow.triangle.pull", tint: StudioColor.accent, at: entry.at) {
                        HStack(spacing: 6) {
                            Text("Committed \(Text(verbatim: String(commit.prefix(7))).monospaced()) to \(Text(verbatim: branch).fontWeight(.semibold)) and pushed")
                            if let pullRequest {
                                Link(destination: pullRequest) { Text("Pull request") }
                            }
                        }
                    } note: {
                        ""
                    }
                }
            }
        }
    }
}

struct KeptTurn: View {
    let agent: String
    let prompt: String
    let answer: String
    let steps: [String]
    let error: String?
    var cost: TurnCost?
    @State private var showsSteps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !prompt.isEmpty {
                Text(verbatim: prompt)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 80)
            }
            HStack(alignment: .top, spacing: 10) {
                AgentAvatar(agentID: agent, size: 24)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(verbatim: "@\(agent)")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(AgentLook.color(agent))
                        if let cost {
                            TurnEngineLabel(engine: cost.engine, usage: TokenUsage(input: cost.inputTokens, output: cost.outputTokens, cached: cost.cachedTokens),
                                            input: cost.inputEstimate.flatMap { try? JSONDecoder().decode(RequestEstimate.self, from: $0) } ?? RequestEstimate())
                        }
                        if !steps.isEmpty {
                            Button {
                                withAnimation(.snappy) { showsSteps.toggle() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: showsSteps ? "chevron.down" : "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                    Text("Steps: \(steps.count)")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if showsSteps {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                                Label { Text(verbatim: step).lineLimit(1).truncationMode(.middle) } icon: {
                                    Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
                                }
                            }
                        }
                        .font(.code(-2))
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    if !answer.isEmpty {
                        if answer.utf8.count > 6_000 {
                            LongReplyLayout { ChatAnswer(source: answer, finished: true) }
                        } else {
                            let text = AnswerText.finished(answer)
                            SelectableAnswer(text: text).answerLinks(text)
                        }
                    }
                    if let error {
                        Label { Text(verbatim: error).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                            .font(.callout)
                            .foregroundStyle(StudioColor.failure)
                    }
                }
            }
        }
    }
}

/// A hand-off or a status change: a quiet row with an icon, what happened, a note and when.
/// Files as they were before the next turn, with a way to bring them back after looking at what that changes.
private struct CheckpointRow: View {
    let trees: [String: String]
    let at: Date
    let workspace: TaskWorkspace
    @State private var changes: [String]?
    @State private var showsChanges = false
    @State private var restoring = false
    @State private var problem: String?

    var body: some View {
        EventRow(symbol: "clock.arrow.circlepath", tint: .secondary, at: at) {
            HStack(spacing: 8) {
                Text("Files kept before the next turn")
                Button("Restore…") {
                    changes = nil
                    showsChanges = true
                    Task { changes = await workspace.filesChanged(since: trees) }
                }
                .buttonStyle(.link)
                .disabled(restoring)
                .popover(isPresented: $showsChanges, arrowEdge: .bottom) { confirmation }
            }
        } note: {
            problem ?? ""
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let changes {
                if changes.isEmpty {
                    Text("The files are as they were then.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Bring the files back as they were before this turn? These changes made since will be lost:")
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(changes, id: \.self) { line in
                                Text(verbatim: line.replacingOccurrences(of: "\t", with: "  "))
                                    .font(.code())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    HStack {
                        Spacer()
                        Button("Cancel") { showsChanges = false }
                            .buttonStyle(.glass)
                            .keyboardShortcut(.cancelAction)
                        Button("Restore Files", role: .destructive) {
                            showsChanges = false
                            restoring = true
                            Task {
                                do {
                                    try await workspace.restore(trees)
                                    problem = nil
                                } catch {
                                    problem = error.localizedDescription
                                }
                                restoring = false
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .frame(width: 380)
    }
}

/// A comment written in the task's tracker: who, where — Jira, GitHub — and its text with its pictures.
private struct TrackerCommentRow: View {
    let author: String
    let text: String
    let at: Date
    let task: UUID
    var tracker: String?

    var body: some View {
        EventRow(symbol: "text.bubble", tint: .secondary, at: at, content: AnyView(TrackerText(text: text, task: task))) {
            let who = Text(verbatim: author.isEmpty ? String(localized: "Someone") : author).fontWeight(.semibold)
            if let tracker {
                Text("\(who) commented in \(Text(verbatim: tracker).fontWeight(.semibold))")
            } else {
                Text("\(who) commented in the tracker")
            }
        } note: {
            ""
        }
    }
}

private struct EventRow<Title: View>: View {
    let symbol: String
    let tint: Color
    let at: Date
    /// Shown under the title in place of a plain note, such as a comment with its pictures.
    var content: AnyView?
    @ViewBuilder let title: () -> Title
    let note: () -> String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "circle.fill" ? 7 : 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                title()
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let content { content }
                let note = note()
                if !note.isEmpty {
                    Text(verbatim: note)
                        .font(.callout)
                        .foregroundStyle(.primary.opacity(0.85))
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            // The day too when it isn't today: a tracker's comments from days before stood as if after today's events.
            Text(at, format: Calendar.current.isDateInToday(at) ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated).hour().minute())
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}

/// The project page with no task chosen.
struct NoTaskChosen: View {
    let hasTasks: Bool
    /// Its task sources' state shows under the button, so an empty board says whether trackers were read.
    var workspace: TaskWorkspace?
    var addSource: ((TaskSourceConfig.Kind) -> Void)?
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
                .buttonStyle(.glassProminent)
            if let workspace { TaskSourcesSyncLine(workspace: workspace, add: addSource).padding(.top, 6) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Sheets

/// A new task, or an edited one: its title, typed; what it is about, typed or dictated; and files attached.
struct NewTaskSheet: View {
    let projectName: String
    var parentTitle: String?
    @State var title = ""
    @State var details = ""
    /// The files attached: the task's own when editing, and those chosen or dropped here.
    @State var attachments: [URL] = []
    var isEditing = false
    let finish: (String?, String, [URL]) -> Void
    @State private var choosesFiles = false
    @State private var dropping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: isEditing ? "Edit Task" : "New Task", subtitle: "What should be done; agents get it with everything done on it so far")
            HStack(spacing: 8) {
                Label { Text(verbatim: projectName) } icon: { Image(systemName: "folder") }
                    .layoutPriority(1)
                if let parentTitle {
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    Text(verbatim: parentTitle).help(parentTitle)
                }
            }
            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            .padding(.horizontal, 20).padding(.bottom, 12)
            Divider()
            Form {
                // The label over a field as wide as the sheet: a hint right-aligned beside it read as a title typed.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Title")
                    TextField("Title", text: $title, prompt: Text("What should be done, in a line"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.title3)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Details")
                        Spacer()
                        DictationButton(text: $details)
                    }
                    TextEditor(text: $details)
                        .font(.body)
                        .frame(minHeight: 200, idealHeight: 300)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Files")
                        Spacer()
                        Button("Attach Files…", systemImage: "paperclip") { choosesFiles = true }
                            .controlSize(.small)
                    }
                    if attachments.isEmpty {
                        Text("Drop files here: screenshots, logs, specs. Agents get their text.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(attachments, id: \.self) { file in
                        HStack(spacing: 6) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false)))
                                .resizable()
                                .frame(width: 16, height: 16)
                            Text(verbatim: file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button { attachments.removeAll { $0 == file } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Remove \(file.lastPathComponent)")
                        }
                        .font(.callout)
                    }
                }
                // The drop highlight reaches past the rows instead of pushing them in from Title's and Details' edge.
                .background {
                    RoundedRectangle(cornerRadius: 6).fill(dropping ? StudioColor.accent.opacity(0.12) : .clear).padding(-4)
                }
            }
            .formStyle(.grouped)
            .dropDestination(for: URL.self) { urls, _ in
                add(urls)
                return !urls.isEmpty
            } isTargeted: { dropping = $0 }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil, "", []) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Create Task") { finish(title, details, attachments) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(minWidth: 780, idealWidth: 820, minHeight: 600, idealHeight: 660)
        .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
    }

    private func add(_ urls: [URL]) {
        for url in urls where url.isFileURL && !attachments.contains(url) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder), !isFolder.boolValue else { continue }
            attachments.append(url)
        }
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
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Give to \(Text(verbatim: "@" + agent.id))") { finish(note) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// A tracker's text with the pictures it shows by name — `[media: name.png]`, `!name.png!` — drawn in place from the
/// task's files once the sync brought them; a picture not here yet keeps its name.
struct TrackerText: View {
    let text: String
    let task: UUID

    private enum Part: Hashable {
        case text(String)
        case file(String)
    }

    private var parts: [Part] {
        var parts: [Part] = []
        var rest = Substring(text)
        let pattern = /\[media: ([^\]\n]+)\]|!([^!|\n\s][^!|\n]*\.[A-Za-z0-9]{2,5})(?:\|[^!\n]*)?!/
        while let match = rest.firstMatch(of: pattern) {
            let before = rest[..<match.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty { parts.append(.text(before)) }
            parts.append(.file(String(match.1 ?? match.2 ?? "").trimmingCharacters(in: .whitespaces)))
            rest = rest[match.range.upperBound...]
        }
        let after = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !after.isEmpty { parts.append(.text(after)) }
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let text):
                    // Trackers write Markdown: bold, code and links shown as such, the lines as they are.
                    MarkdownText(text: text, font: .callout)
                        .foregroundStyle(.primary.opacity(0.85))
                case .file(let name):
                    TrackerPicture(file: TaskAttachments.folder(of: task).appending(path: name), name: name)
                }
            }
        }
    }
}

/// One picture of a tracker's comment: shown at most 480 wide, opened in Preview on a click.
private struct TrackerPicture: View {
    let file: URL
    let name: String
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                AnswerAttachment(file: file) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: min(480, image.size.width), alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: name))
            } else {
                Label { Text(verbatim: name) } icon: { Image(systemName: "photo") }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Comes with the tracker’s next sync")
            }
        }
        .task(id: file) {
            image = nil
            let file = file
            let preview = await Task.detached(priority: .utility) {
                Thumbnails.make(file, pixels: 960)
            }.value
            guard !Task.isCancelled else { return }
            image = preview
        }
    }
}

/// The tracker's key of a task — SHN-6476, #12 — in the task's line: a click copies it, its menu copies the link
/// or the key with the title, as a commit or a message wants it.
struct TaskKeyChip: View {
    let key: String
    let title: String
    let url: URL?
    @State private var copied = false

    var body: some View {
        Button(action: { copy(key) }) {
            HStack(spacing: 4) {
                Text(verbatim: key).font(.code().weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copied ? StudioColor.success : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy \(key)")
        .contextMenu {
            Button("Copy \(key)") { copy(key) }
            Button("Copy “\(key) \(title)”") { copy("\(key) \(title)") }
            if let url {
                Button("Copy Link") { copy(url.absoluteString) }
                Divider()
                Link("Open in the Tracker", destination: url)
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { copied = false }
        }
    }
}

/// A task's new title, asked on its own: from the Kanban's cards, the sidebar and the task's menu. A task from a
/// tracker keeps the title given here; the tracker's item keeps its own.
struct RenameTaskSheet: View {
    let task: ProjectTask
    let finish: (String?) -> Void
    @State private var title: String

    init(task: ProjectTask, finish: @escaping (String?) -> Void) {
        self.task = task
        self.finish = finish
        _title = State(initialValue: task.title)
    }

    private var isEmpty: Bool { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Rename Task", subtitle: "The title it shows here; a tracker’s item keeps its own")
            Divider()
            TextField("Title", text: $title, prompt: Text("What should be done, in a line"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.title3)
                .onSubmit { if !isEmpty { finish(title) } }
                .padding(16)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { finish(title) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520)
    }
}

extension View {
    /// Shows the rename sheet for the task `renaming` holds, and renames it in `workspace`.
    func renamingTask(_ renaming: Binding<ProjectTask?>, in workspace: TaskWorkspace) -> some View {
        sheet(item: renaming) { task in
            RenameTaskSheet(task: task) { title in
                renaming.wrappedValue = nil
                if let title { workspace.rename(task, to: title, details: workspace.task(task.id)?.details ?? task.details) }
            }
        }
    }
}

/// Reuse line wrapping across nearby widths while a split pane moves.
private struct LongReplyLayout: Layout {
    // A sidebar toggle repeatedly proposes the same two widths for a finished answer.
    struct Cache {
        var measurements: [CGFloat: CGSize] = [:]
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    private func width(_ proposed: CGFloat) -> CGFloat {
        guard proposed.isFinite, proposed > 320 else { return proposed }
        return min(800, (proposed / 32).rounded(.down) * 32)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let target = width(proposal.width ?? 800)
        if let size = cache.measurements[target] { return size }
        let size = text.sizeThatFits(ProposedViewSize(width: target, height: nil))
        if cache.measurements.count >= 4 { cache.measurements.removeAll(keepingCapacity: true) }
        cache.measurements[target] = size
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: width(proposal.width ?? 800), height: nil))
    }
}

/// Keep requests visible while the user reads a different part of the parent conversation.
private struct SubtaskRequests: View {
    let root: UUID
    let workspace: TaskWorkspace
    let open: (UUID) -> Void

    var body: some View {
        let pending = workspace.pendingRequests(under: root)
        if let first = pending.first {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
                Button { open(first.task.id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "@\(first.approval.requester) · \(first.task.title)")
                            .font(.callout.weight(.semibold)).lineLimit(2)
                        Text(verbatim: detail(first)).lineLimit(2).font(.caption.monospaced())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: detail(first)))
                Menu {
                    ForEach(pending) { request in
                        Button { open(request.task.id) } label: {
                            Text(verbatim: "@\(request.approval.requester) · \(request.task.title) · \(request.approval.spec.name) (\(request.count))")
                        }
                    }
                } label: {
                    Text("Requests (\(pending.reduce(0) { $0 + $1.count }))")
                }
                .fixedSize()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(StudioColor.waiting.opacity(0.1))
        }
    }

    private func detail(_ request: TaskRequest) -> String {
        let text = request.approval.summary
        return request.approval.spec.name + (text.isEmpty ? "" : " · " + text)
    }
}
