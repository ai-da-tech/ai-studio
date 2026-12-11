import AgentKit
import Store
import StudioArt
import SwiftUI

// MARK: Feed

/// What automations did, newest first: each run with where its work is, its status and the agent's last words.
struct FeedView: View {
    let automations: Automations
    let openTask: (Project, ProjectTask) -> Void
    let openChat: (Chat) -> Void

    var body: some View {
        SectionPage(title: "Feed", subtitle: "What automations did, newest first") {
            if automations.runs.isEmpty {
                EmptyPage(symbol: "list.bullet.rectangle", title: "Nothing yet", message: "Runs of your automations show up here with their results. Set one up in Automations, such as a review of new commits.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(automations.runs) { run in
                            FeedRow(run: run, automation: automations.automation(run.automationID), result: automations.result(of: run)) {
                                let result = automations.result(of: run)
                                if let project = result.project, let task = result.task { openTask(project, task) } else if let chat = result.chat { openChat(chat) }
                            }
                        }
                    }
                    .pageWidth(.reading)
                    .padding(20)
                }
            }
        }
    }
}

private struct FeedRow: View {
    let run: AutomationRun
    let automation: Automation?
    let result: Automations.Result
    let open: () -> Void

    var body: some View {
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
                        Text(run.startedAt, format: .relative(presentation: .named))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let error = run.error {
                        Text(verbatim: error).font(.callout).foregroundStyle(StudioColor.failure)
                    } else if let answer = result.answer, !answer.isEmpty {
                        // Agents answer in Markdown: `code`, **bold** and links show as such, not as their marks.
                        Text((try? AttributedString(markdown: answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(answer))
                            .font(.callout)
                            .lineLimit(4)
                            .foregroundStyle(.primary.opacity(0.85))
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
            .padding(12)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
    let projects: ProjectList
    @State private var editing: Automation?
    @AppStorage("FocusPausesAutomations") private var pausedByFocus = false

    var body: some View {
        SectionPage(title: "Automations", subtitle: "Work agents do on their own: on a schedule, when commits land, before an event or from Shortcuts") {
            VStack(spacing: 0) {
                // Only when there is something to say: an error, or the Focus pausing them.
                if let error = automations.errorMessage ?? automations.calendarError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(StudioColor.failure)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
                } else if pausedByFocus {
                    Label("Paused while the Focus is on; Run Now still works.", systemImage: "moon.fill")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
                }
                if automations.automations.isEmpty {
                    EmptyPage(symbol: "clock.arrow.2.circlepath", title: "No automations", message: "An automation gives an agent work on a schedule or when new commits land, such as reviewing every push to main.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(automations.automations) { automation in
                                AutomationCard(automation: automation, automations: automations, project: automation.projectID.flatMap(projects.project)) {
                                    editing = automation
                                }
                            }
                        }
                        .pageWidth(.reading)
                        .padding(20)
                    }
                }
            }
        } accessory: {
            Menu {
                ForEach(projects.projects) { project in
                    Button("Review New Commits in \(project.name)") { editing = .commitReview(projectID: project.id) }
                }
                Divider()
                Button("New Automation…") {
                    editing = Automation(name: "", trigger: .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]),
                                         projectID: projects.projects.first?.id, agentID: "default", prompt: "")
                }
            } label: {
                Label("Add Automation", systemImage: "plus").labelStyle(.titleAndIcon)
            }
            .fixedSize()
        }
        .sheet(item: $editing) { automation in
            AutomationSheet(automation: automation, projects: projects) { saved in
                if let saved { automations.save(saved) }
                editing = nil
            }
        }
    }
}

private struct AutomationCard: View {
    let automation: Automation
    let automations: Automations
    let project: Project?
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
                    Text(verbatim: "\(automation.trigger.summary) · \(project?.name ?? String(localized: "Chat")) · @\(automation.agentID)")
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
        case .every: "timer"
        case .daily: "calendar.badge.clock"
        case .newCommits: "arrow.triangle.branch"
        case .beforeEvent: "calendar"
        case .shortcut: "square.2.layers.3d"
        }
    }

    var summary: String {
        switch self {
        case .every(let minutes):
            minutes % 60 == 0 ? String(localized: "Every \(minutes / 60) h") : String(localized: "Every \(minutes) min")
        case .daily(let hour, let minute, let weekdays):
            String(format: "%02d:%02d", hour, minute) + (weekdays.isEmpty ? String(localized: " daily")
                : " " + weekdays.sorted().map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", "))
        case .newCommits(let branch):
            branch.isEmpty ? String(localized: "New commits on the current branch") : String(localized: "New commits on \(branch)")
        case .beforeEvent(let minutes, let titleContains):
            titleContains.isEmpty ? String(localized: "\(minutes) min before each event")
                : String(localized: "\(minutes) min before “\(titleContains)”")
        case .shortcut:
            String(localized: "From Shortcuts")
        }
    }
}

/// Making or changing an automation: what it does, when, where and with whom.
private struct AutomationSheet: View {
    @State var automation: Automation
    let projects: ProjectList
    let finish: (Automation?) -> Void

    private enum Kind: Hashable { case every, daily, commits, event, shortcut }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Automation", subtitle: "Work an agent does on its own; each run is a task in the project, or a chat")
            Divider()
            Form {
                Section {
                    TextField("Name", text: $automation.name, prompt: Text("Review new commits"))
                    Picker("Where", selection: $automation.projectID) {
                        Text("A chat on this Mac").tag(UUID?.none)
                        ForEach(projects.projects) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                    }
                    Picker("Agent", selection: $automation.agentID) {
                        ForEach(agentIDs, id: \.self) { Text(verbatim: "@\($0)").tag($0) }
                    }
                }
                Section("When") {
                    Picker("Trigger", selection: kind) {
                        Text("Every few minutes").tag(Kind.every)
                        Text("At a time of day").tag(Kind.daily)
                        if automation.projectID != nil { Text("When new commits land").tag(Kind.commits) }
                        Text("Before a calendar event").tag(Kind.event)
                        Text("From Shortcuts").tag(Kind.shortcut)
                    }
                    switch automation.trigger {
                    case .every(let minutes):
                        Stepper(value: Binding(get: { minutes }, set: { automation.trigger = .every(minutes: max(5, $0)) }), in: 5...1440, step: 5) {
                            Text("Every \(minutes) min")
                        }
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
                                .buttonStyle(.borderedProminent)
                                .tint(isOn ? StudioColor.accent : .secondary.opacity(0.3))
                                .controlSize(.small)
                            }
                            Spacer()
                            Text(weekdays.isEmpty ? "Every day" : "").font(.caption).foregroundStyle(.secondary)
                        }
                    case .newCommits(let branch):
                        TextField("Branch", text: Binding(get: { branch }, set: { automation.trigger = .newCommits(branch: $0.trimmingCharacters(in: .whitespaces)) }),
                                  prompt: Text("The current branch when empty"))
                    case .beforeEvent(let minutes, let titleContains):
                        Stepper(value: Binding(get: { minutes }, set: { automation.trigger = .beforeEvent(minutes: $0, titleContains: titleContains) }), in: 0...240, step: 5) {
                            Text("\(minutes) min before it starts")
                        }
                        TextField("Title contains", text: Binding(get: { titleContains }, set: { automation.trigger = .beforeEvent(minutes: minutes, titleContains: $0) }),
                                  prompt: Text("Any event when empty"))
                        Text("The agent gets the event: its title, time, place, notes and who is invited. All-day events are left out.")
                            .font(.caption).foregroundStyle(.secondary)
                    case .shortcut:
                        Text("Runs when a shortcut runs it with the “Run Automation” action — in Shortcuts’ own automations too: when a Focus turns on, at a place, when an app opens.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Stepper(value: $automation.dailyLimit, in: 1...200) {
                        Text("At most \(automation.dailyLimit) runs a day")
                    }
                }
                Section("What to do") {
                    TextField("Prompt", text: $automation.prompt, prompt: Text("What the agent should do each time"), axis: .vertical)
                        .lineLimit(4...10)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { finish(automation) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(automation.name.trimmingCharacters(in: .whitespaces).isEmpty || automation.prompt.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 560, height: 640)
        .onChange(of: automation.projectID) {
            if automation.projectID == nil, case .newCommits = automation.trigger { automation.trigger = .daily(hour: 9, minute: 0, weekdays: []) }
            if !agentIDs.contains(automation.agentID) { automation.agentID = agentIDs.first ?? "default" }
        }
    }

    private var agentIDs: [String] {
        guard let id = automation.projectID, let project = projects.project(id) else { return AgentProfile.builtIn.map(\.id) }
        return project.agentIDs.isEmpty ? ["default"] : project.agentIDs
    }

    private var kind: Binding<Kind> {
        Binding(
            get: {
                switch automation.trigger {
                case .every: .every
                case .daily: .daily
                case .newCommits: .commits
                case .beforeEvent: .event
                case .shortcut: .shortcut
                }
            },
            set: { kind in
                switch kind {
                case .every: automation.trigger = .every(minutes: 60)
                case .daily: automation.trigger = .daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])
                case .commits: automation.trigger = .newCommits(branch: "")
                case .event: automation.trigger = .beforeEvent(minutes: 10, titleContains: "")
                case .shortcut: automation.trigger = .shortcut
                }
            }
        )
    }
}
