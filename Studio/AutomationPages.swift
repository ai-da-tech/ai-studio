import AgentKit
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

// MARK: Feed

/// Review approvals and open the original results of scheduled and manual runs.
struct FeedView: View {
    let automations: Automations
    let jobs: ServerJobs
    let projects: ProjectList
    let manage: () -> Void
    @State private var editingJob: ServerJob?
    @State private var query = ""
    @State private var source = FeedItem.Filter.all
    let openTask: (Project, ProjectTask) -> Void
    let openChat: (Chat) -> Void

    var body: some View {
        SectionPage(title: "Feed", subtitle: "Automation runs and server jobs") {
            let done = jobs.jobs.filter { $0.problem != nil || $0.isOver || $0.finishedAt != nil || $0.jobState == .running || $0.jobState == .rollingBack }
            let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let items = FeedItem.merged(runs: automations.runs, jobs: done,
                                        scenarios: automations.automations, query: search, filter: source)
            let requests = source.showsRequests ? automations.requests.filter {
                search.isEmpty || [$0.project.name, $0.task.title, $0.approval.requester, $0.approval.spec.name]
                    .joined(separator: " ").localizedStandardContains(search)
            } : []
            VStack(spacing: 0) {
                HStack {
                    Picker("Source", selection: $source) {
                        Text("All").tag(FeedItem.Filter.all)
                        Text("Approval requests").tag(FeedItem.Filter.requests)
                        Text("Automations").tag(FeedItem.Filter.automations)
                        Text("Server jobs").tag(FeedItem.Filter.jobs)
                        Text("Launch and server errors").tag(FeedItem.Filter.errors)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                    TextField("Name, agent or server", text: $query).textFieldStyle(.roundedBorder)
                    if source != .all || !query.isEmpty {
                        Button { source = .all; query = "" } label: {
                            Label("Clear filters", systemImage: "xmark.circle")
                        }.labelStyle(.iconOnly).help("Clear filters")
                    }
                    Button("Automations", action: manage)
                }.padding(12)
                if let error = automations.errorMessage ?? jobs.errorMessage {
                    Text(verbatim: error).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
                if items.isEmpty && requests.isEmpty {
                    ContentUnavailableView {
                        if source == .requests {
                            Label("No pending requests", systemImage: "hand.raised")
                        } else {
                            Label("No runs found", systemImage: "list.bullet.rectangle")
                        }
                    } actions: {
                        if source != .all || !search.isEmpty {
                            Button("Clear filters") { source = .all; query = "" }
                        } else {
                            Button("Automations", action: manage)
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(requests) { request in
                                Button { openTask(request.project, request.task) } label: {
                                    HStack {
                                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                                        VStack(alignment: .leading) {
                                            Text(verbatim: "\(request.project.name) · \(request.task.title)").lineLimit(1)
                                            Text(verbatim: "@\(request.approval.requester) · \(request.approval.spec.name)")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text("Review request")
                                    }
                                    .padding(12)
                                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                                }.buttonStyle(.plain)
                            }
                            ForEach(items) { item in
                                switch item {
                                case .run(let run):
                                    let result = automations.result(of: run)
                                    let scenario = automations.automation(run.automationID)
                                    FeedRow(run: run, automation: scenario, result: result, rerun: {
                                        if let scenario { automations.runNow(scenario) }
                                    }) {
                                        if let project = result.project, let task = result.task { openTask(project, task) }
                                        else if let chat = result.chat { openChat(chat) }
                                    }
                                case .job(let job):
                                    ServerJobCard(job: job, jobs: jobs) { editingJob = $0 }
                                }
                            }
                        }
                        .pageWidth(.reading)
                        .padding(20)
                    }
                }
            }
        }
        .sheet(item: $editingJob) { job in
            ServerJobSheet(job: job, jobs: jobs, projects: projects) { editingJob = nil }
        }
    }
}

private struct FeedRow: View {
    let run: AutomationRun
    let automation: Automation?
    let result: Automations.Result
    let rerun: () -> Void
    let open: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            summary
            if run.error == nil, let answer = result.answer, !answer.isEmpty {
                if expanded || answer.count <= 350 {
                    MarkdownText(text: answer, font: .callout).textSelection(.enabled)
                } else {
                    Text(verbatim: String(answer.prefix(350)) + "…").font(.callout).lineLimit(4)
                }
            }
            FlowLayout(spacing: 8, centerVertically: true) {
                if let answer = result.answer, run.error == nil {
                    if answer.count > 350 {
                        Button(expanded ? String(localized: "Collapse") : String(localized: "Expand")) { expanded.toggle() }
                    }
                    if !answer.isEmpty {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(answer, forType: .string)
                        }
                    }
                }
                if result.task != nil || result.chat != nil {
                    Button("Open", action: open)
                } else if run.outcome == .started {
                    Text("Original task or chat unavailable").foregroundStyle(.secondary)
                }
                if automation != nil {
                    Button("Run Now", action: rerun)
                        .disabled(result.task?.status == .running || result.task?.status == .queued)
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private var summary: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 12) {
                AgentAvatar(agentID: automation?.agentID ?? "default", size: 28)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: automation?.name ?? String(localized: "Removed automation"))
                            .font(.body.weight(.medium))
                        Text(verbatim: "· " + run.reason)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        if let project = result.project { Text(verbatim: project.name) } else if result.chat != nil { Text("Chat") }
                        Text(verbatim: "·")
                        Text(run.startedAt, format: .dateTime.day().month().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let error = run.error {
                        Text(verbatim: error).font(.callout).foregroundStyle(StudioColor.failure)
                    }
                }
                Spacer()
                if let task = result.task {
                    HStack(spacing: 6) {
                        StatusDot(status: task.status)
                        Text(task.status.title)
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(task.status.color.opacity(0.14), in: Capsule())
                } else if run.outcome == .failed {
                    Label("Didn’t start", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(StudioColor.failure)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(result.task == nil && result.chat == nil)
    }
}

// MARK: Automations

/// The automations: what each does and when, on or off, with its last runs; a ready-made commit review.
struct AutomationsPage: View {
    let automations: Automations
    let jobs: ServerJobs
    let projects: ProjectList
    @State private var editing: Automation?
    @State private var editingJob: ServerJob?
    @State private var creating = false
    @AppStorage("FocusPausesAutomations") private var pausedByFocus = false

    private struct Group {
        let id: String
        let title: String
        let project: Project?
        let automations: [Automation]
        var jobs: [ServerJob] = []
    }

    /// The projects in the sidebar's order with their automations, then the ones that run as chats.
    private var groups: [Group] {
        var found = projects.projects.compactMap { project -> Group? in
            let own = automations.automations.filter { $0.projectID == project.id }
            let ownJobs = jobs.jobs(of: project.id)
            return own.isEmpty && ownJobs.isEmpty ? nil : Group(id: project.id.uuidString, title: project.name, project: project, automations: own, jobs: ownJobs)
        }
        let known = Set(projects.projects.map(\.id))
        let rest = automations.automations.filter { $0.projectID.map { !known.contains($0) } ?? true }
        if !rest.isEmpty { found.append(Group(id: "chats", title: String(localized: "Chats on this Mac"), project: nil, automations: rest)) }
        let loose = jobs.jobs.filter { $0.projectID.map { !known.contains($0) } ?? true }
        if !loose.isEmpty { found.append(Group(id: "servers", title: String(localized: "On servers, of no project"), project: nil, automations: [], jobs: loose)) }
        return found
    }

    var body: some View {
        SectionPage(title: "Automations", subtitle: "Run once or repeat on this Mac or a remote server.") {
            VStack(spacing: 0) {
                // Only when there is something to say: an error, or the Focus pausing them.
                if let error = automations.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(StudioColor.failure)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
                } else if pausedByFocus {
                    Label("Paused while the Focus is on; Run Now still works.", systemImage: "moon.fill")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
                }
                if automations.automations.isEmpty, jobs.jobs.isEmpty {
                    EmptyPage(symbol: "clock.arrow.2.circlepath", title: "No automations", message: "A scenario is a question an agent answers on its own each morning — what fell over in a cluster, which tasks moved, what waits for your review.") {
                        Button("New Automation…") { creating = true }
                            .buttonStyle(.glass)
                    }
                } else {
                    ScrollView {
                        // Under the project each belongs to — where Edit Project → Automations shows the same ones.
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(groups, id: \.id) { group in
                                Label { Text(verbatim: group.title) } icon: { Image(systemName: group.project == nil ? "bubble.left.and.bubble.right" : "folder") }
                                    .font(.headline)
                                    .padding(.top, 6)
                                ForEach(group.automations) { automation in
                                    AutomationCard(automation: automation, automations: automations, project: group.project, showsProject: false) {
                                        editing = automation
                                    }
                                }
                                ForEach(group.jobs) { job in
                                    ServerJobCard(job: job, jobs: jobs) { editingJob = $0 }
                                }
                            }
                        }
                        .pageWidth(.reading)
                        .padding(20)
                    }
                }
            }
        } accessory: {
            HStack {
                Button { creating = true } label: {
                    Label("New Automation…", systemImage: "plus").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
            }
            .fixedSize()
        }
        #if DEBUG
        // `-StudioSheet automation` opens the first automation, or a new morning summary, for screenshots;
        // `automationEnd` the first with files, scrolled to its end; `automationFile` a new one with the file
        // `-StudioAutomationFile` names, opened. Once the automations are read.
        .task {
            guard DebugSheet.wants("automation") || DebugSheet.wants("automationEnd") || DebugSheet.wants("automationFile") else { return }
            try? await Task.sleep(for: .seconds(1))
            if DebugSheet.wants("automationFile"), let file = UserDefaults.standard.string(forKey: "StudioAutomationFile") {
                var automation = Automation.morningSummary(projectID: projects.projects.first?.id)
                automation.files = [file]
                editing = automation
                return
            }
            editing = automations.automations.first { !$0.files.isEmpty || !DebugSheet.wants("automationEnd") }
                ?? automations.automations.first ?? .morningSummary(projectID: projects.projects.first?.id)
        }
        #endif
        .sheet(isPresented: $creating) {
            NewAutomationSheet(projects: projects, automations: automations, jobs: jobs)
        }
        .sheet(item: $editing) { automation in
            AutomationSheet(automation: automation, projects: projects) { saved in
                if let saved { automations.save(saved) }
                editing = nil
            }
        }
        .sheet(item: $editingJob) { job in
            ServerJobSheet(job: job, jobs: jobs, projects: projects) { editingJob = nil }
        }
    }
}

struct AutomationCard: View {
    let automation: Automation
    let automations: Automations
    let project: Project?
    /// Off where the project is already said: under its heading, in its own settings.
    var showsProject = true
    let edit: () -> Void

    private var lastRuns: [AutomationRun] {
        Array(automations.runs.filter { $0.automationID == automation.id }.prefix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: automation.trigger.symbol)
                    .foregroundStyle(StudioColor.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: automation.name).font(.body.weight(.medium))
                    Text(verbatim: ([String(localized: "This Mac"), automation.trigger.summary] + (showsProject ? [project?.name ?? String(localized: "Chat")] : []) + ["@\(automation.agentID)"]).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { automations.runNow(automation) } label: { Image(systemName: "play.fill") }
                    .buttonStyle(.borderless)
                    .help("Run now")
                    .disabled(!automation.isEnabled)
                Button(action: edit) { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help("Edit")
                Toggle("On", isOn: Binding(get: { automation.isEnabled }, set: { automations.setEnabled($0, for: automation) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
            }
            ForEach(lastRuns) { run in
                HStack(spacing: 6) {
                    Image(systemName: run.outcome == .failed ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .foregroundStyle(run.outcome == .failed ? StudioColor.failure : .secondary)
                    Text(run.startedAt, format: .relative(presentation: .named))
                    Text(verbatim: "· " + (run.error ?? run.reason)).lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 32)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .opacity(automation.isEnabled ? 1 : 0.6)
        .contextMenu {
            Button("Run Now") { automations.runNow(automation) }
            Button("Edit…", action: edit)
            Divider()
            Button("Delete Automation", role: .destructive) { automations.remove(automation) }
        }
    }
}

extension Automation.Trigger {
    var symbol: String {
        switch self {
        case .once: "calendar"
        case .daily: "calendar.badge.clock"
        case .every: "repeat"
        case .shortcut: "square.2.layers.3d"
        }
    }

    var summary: String {
        switch self {
        case .once(let date): date.formatted(date: .abbreviated, time: .shortened)
        case .daily(let hour, let minute, let weekdays):
            String(format: "%02d:%02d", hour, minute) + (weekdays.isEmpty ? String(localized: " daily")
                : " " + weekdays.sorted().map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", "))
        case .every(let minutes):
            Self.every(minutes)
        case .shortcut:
            String(localized: "From Shortcuts")
        }
    }

    /// "Every 15 min", "Every 2 h".
    static func every(_ minutes: Int) -> String {
        minutes % 60 == 0 ? String(localized: "Every \(minutes / 60) h") : String(localized: "Every \(minutes) min")
    }
}

/// Making or changing an automation: what it does, when, where and with whom.
struct AutomationSheet: View {
    @State var automation: Automation
    let projects: ProjectList
    /// Made from a project's settings: it is that project's, and the sheet doesn't ask where.
    var ofProject = false
    let finish: (Automation?) -> Void

    private enum Kind: Hashable { case once, daily, every, shortcut }
    @State private var checked: Automation?
    @State private var issue: String?
    @State private var attaching = false
    /// An attached file opened to read or edit.
    @State private var opened: OpenedFile?
    private struct OpenedFile: Identifiable { let path: String; var id: String { path } }
    /// What an attached file may be: Markdown and other text.
    static let attachable: [UTType] = [UTType(filenameExtension: "md"), .plainText, .text].compactMap { $0 }
    /// What "every" offers: from a quarter of an hour, since each run is an agent's turn.
    static let intervals = [15, 30, 60, 120, 240, 480, 720]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Automation", subtitle: "AI Studio must be open on this Mac. Missed runs start when it reopens.")
            Divider()
            Form {
                Section {
                    TextField("Name", text: $automation.name, prompt: Text("Morning: the cluster"))
                    if ofProject {
                        LabeledContent("Where") { Text(verbatim: automation.projectID.flatMap(projects.project)?.name ?? "") }
                    } else {
                        Picker("Where", selection: $automation.projectID) {
                            Text("A chat on this Mac").tag(UUID?.none)
                            ForEach(projects.projects) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                        }
                    }
                    Picker("Agent", selection: $automation.agentID) {
                        if !agentIDs.contains(automation.agentID) {
                            Text("Agent @\(automation.agentID) is unavailable").tag(automation.agentID).disabled(true)
                        }
                        ForEach(agentIDs, id: \.self) { Text(verbatim: "@\($0)").tag($0) }
                    }
                }
                Section("When") {
                    Picker("Trigger", selection: kind) {
                        Text("Run once").tag(Kind.once)
                        Text("At a time of day").tag(Kind.daily)
                        Text("Repeatedly").tag(Kind.every)
                        Text("Only from Shortcuts").tag(Kind.shortcut)
                    }
                    switch automation.trigger {
                    case .once(let date):
                        DatePicker("Start time", selection: Binding(get: { date }, set: {
                            automation.trigger = .once($0)
                            automation.isEnabled = true
                        }), in: Date.now...)
                    case .daily(let hour, let minute, let weekdays):
                        DatePicker("Time", selection: Binding(
                            get: { Calendar.current.date(from: DateComponents(hour: hour, minute: minute)) ?? .now },
                            set: { let parts = Calendar.current.dateComponents([.hour, .minute], from: $0); automation.trigger = .daily(hour: parts.hour ?? 9, minute: parts.minute ?? 0, weekdays: weekdays) }
                        ), displayedComponents: .hourAndMinute)
                        HStack(spacing: 4) {
                            ForEach(1...7, id: \.self) { day in
                                let isOn = weekdays.contains(day)
                                Button(Calendar.current.veryShortWeekdaySymbols[day - 1]) {
                                    var days = weekdays
                                    if isOn { days.remove(day) } else { days.insert(day) }
                                    automation.trigger = .daily(hour: hour, minute: minute, weekdays: days)
                                }
                                .buttonStyle(.glassProminent)
                                .tint(isOn ? StudioColor.accent : .secondary.opacity(0.3))
                                .controlSize(.small)
                            }
                            Spacer()
                            Text(weekdays.isEmpty ? "Every day" : "").font(.caption).foregroundStyle(.secondary)
                        }
                    case .every(let minutes):
                        Picker("Every", selection: Binding(get: { minutes }, set: { automation.trigger = .every(minutes: $0) })) {
                            ForEach(Self.intervals.contains(minutes) ? Self.intervals : (Self.intervals + [minutes]).sorted(), id: \.self) {
                                Text(verbatim: Self.span($0)).tag($0)
                            }
                        }
                        Text("Counted from its last run, while AI Studio is open. The next run waits while the last one is still at work, so runs don’t pile up.")
                            .font(.caption).foregroundStyle(.secondary)
                    case .shortcut:
                        Text("Runs when a shortcut runs it with the “Run Automation” action — in Shortcuts’ own automations too: when a Focus turns on, at a place, when an app opens.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if case .daily = automation.trigger {
                        Text("A time missed while AI Studio was closed runs once when it opens. Any automation also runs from Shortcuts.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    // Under its header, from the left: a long prompt beside a label read right-aligned.
                    TextField("Prompt", text: $automation.prompt, prompt: Text("What fell over in the cluster overnight, and why?"), axis: .vertical)
                        .lineLimit(4...10)
                        .labelsHidden()
                    // Files whose text goes with the prompt: a runbook, a checklist (the user, 2026-12-16).
                    ForEach(automation.files, id: \.self) { path in
                        let readable = FileManager.default.isReadableFile(atPath: (path as NSString).expandingTildeInPath)
                        HStack(spacing: 6) {
                            // The file opens to read and edit in place (the user, 2026-12-17).
                            Button { opened = OpenedFile(path: path) } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                                    Text(verbatim: (path as NSString).lastPathComponent)
                                    Text(verbatim: ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                                        .foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!readable)
                            .help(AttachedFileSheet.isMarkdown(path) ? "Read and edit the file" : "Edit the file")
                            if !readable {
                                Text("Not found").font(.caption).foregroundStyle(StudioColor.failure)
                            } else {
                                Button { opened = OpenedFile(path: path) } label: { Image(systemName: "square.and.pencil") }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .help("Edit the file")
                                    .accessibilityLabel("Edit \((path as NSString).lastPathComponent)")
                            }
                            Button { automation.files.removeAll { $0 == path } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("Detach the file")
                                .accessibilityLabel("Detach \((path as NSString).lastPathComponent)")
                        }
                        .font(.callout)
                    }
                    Button { attaching = true } label: { Label("Attach a File…", systemImage: "paperclip") }
                        .buttonStyle(.borderless)
                } header: {
                    Text("Instructions")
                } footer: {
                    Text("Auto runs tools without asking, including edits and external actions. Explicit approval requirements block the action. Describe the steps and output format here or attach a trusted Markdown or text file. Each run reads the files again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .dropDestination(for: URL.self) { urls, _ in return attach(urls) }
            }
            .formStyle(.grouped)
            #if DEBUG
            .defaultScrollAnchor(DebugSheet.wants("automationEnd") ? .bottom : .top)
            #endif
            Divider()
            HStack {
                if let issue = configurationIssue ?? issue {
                    Label { Text(verbatim: issue).lineLimit(3) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(StudioColor.failure).font(.caption)
                } else if checked == automation {
                    Label("Agent and instructions checked", systemImage: "checkmark.circle").font(.caption)
                }
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    if case .once(let date) = automation.trigger, date <= .now {
                        issue = String(localized: "Choose a future start time.")
                        checked = nil
                        return
                    }
                    finish(automation)
                }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(checked != automation || configurationIssue != nil)
            }
            .padding(16)
        }
        .frame(width: 560, height: 640)
        .task(id: automation) {
            let draft = automation
            checked = nil
            issue = nil
            guard !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  draft.hasInstructions, agentIDs.contains(draft.agentID) else { return }
            if case .once(let date) = draft.trigger, date <= .now {
                issue = String(localized: "Choose a future start time.")
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
                try await Task.detached { _ = try draft.promptWithFiles() }.value
                if !Task.isCancelled { checked = draft }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
        .sheet(item: $opened) { file in
            AttachedFileSheet(path: file.path) { opened = nil }
        }
        #if DEBUG
        .task {
            guard DebugSheet.wants("automationFile"), let first = automation.files.first else { return }
            try? await Task.sleep(for: .seconds(0.5))
            opened = OpenedFile(path: first)
        }
        #endif
        .fileImporter(isPresented: $attaching, allowedContentTypes: Self.attachable, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { _ = attach(urls) }
        }
        .onChange(of: automation.projectID) {
            if !agentIDs.contains(automation.agentID) { automation.agentID = agentIDs.first ?? "default" }
        }
    }

    /// Adds text files not attached yet; others (pictures, folders) are left out.
    private func attach(_ urls: [URL]) -> Bool {
        let paths = urls.filter { url in
            guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) ?? (url.pathExtension.isEmpty ? .plainText : nil) else { return false }
            return type.conforms(to: .text) || url.pathExtension.lowercased() == "md"
        }.map { $0.path(percentEncoded: false) }.filter { !automation.files.contains($0) }
        automation.files += paths
        return !paths.isEmpty
    }

    /// "15 minutes", "2 hours", as the system writes them.
    static func span(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    private var availableAgents: [AgentProfile] {
        guard let id = automation.projectID else { return ChatList.agents }
        guard let project = projects.project(id) else { return [] }
        return TaskWorkspace.agents(of: project)
    }

    private var agentIDs: [String] { availableAgents.map(\.id) }

    private var configurationIssue: String? {
        guard let agent = availableAgents.first(where: { $0.id == automation.agentID }) else {
            return String(localized: "Agent @\(automation.agentID) is unavailable")
        }
        guard ExternalAgents.shared.agent(for: agent) == nil,
              ExternalAgents.shared.cliAgent(for: agent) == nil else { return nil }
        let project = automation.projectID.flatMap(projects.project)
        let provider = (project.map { TaskWorkspace.policy(for: agent, in: $0) } ?? .standard(agent)).provider
        guard !provider.isReady else { return nil }
        return String(localized: "Add an API key for \(provider.title) in Agents → Providers, or pick another provider there.")
    }

    private var kind: Binding<Kind> {
        Binding(
            get: {
                switch automation.trigger {
                case .once: .once
                case .daily: .daily
                case .every: .every
                case .shortcut: .shortcut
                }
            },
            set: { kind in
                switch kind {
                case .once:
                    automation.trigger = .once(Date.now.addingTimeInterval(3600))
                    automation.isEnabled = true
                case .daily: automation.trigger = .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])
                case .every: automation.trigger = .every(minutes: 60)
                case .shortcut: automation.trigger = .shortcut
                }
            }
        )
    }
}
