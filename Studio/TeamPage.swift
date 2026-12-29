import Store
import StudioArt
import SwiftUI
import TaskSources

/// What the Team page read of one team: its people, its open issues, and what the tracker offers to change them.
@MainActor @Observable final class TeamPageModel {
    var issues: [TeamIssue] = []
    var people: [TeamMember] = []
    private(set) var supportsAssignment = false
    var isLoading = false
    var error: String?
    /// What is being changed in the tracker now.
    var busy: String?
    /// The moves each issue offers, read when it is chosen.
    var outcomes: [String: [TrackerOutcome]] = [:]
    var priorities: [String] = []
    /// The open sprints with the team's issues, where the tracker has sprints.
    var sprints: [TeamSprint] = []
    private(set) var loadedTeam: PeopleTeam?

    func load(_ team: PeopleTeam, through jira: any TeamTracker) async {
        supportsAssignment = jira.canAssign
        isLoading = true
        defer { isLoading = false }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { demo(team); return }
        #endif
        do {
            async let people = jira.people(of: team)
            let issues = try await jira.issues(of: team)
            self.people = await people
            self.issues = issues
            // A site without Jira Software has no sprints: the page just shows none.
            sprints = jira.hasSprints ? ((try? await jira.sprints(of: team)) ?? []) : []
            // Teams may be on different trackers: the priorities are the team's source's, read again with another.
            if priorities.isEmpty || loadedTeam?.sourceID != team.sourceID { priorities = (try? await jira.priorities()) ?? [] }
            loadedTeam = team
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The moves of the chosen issues, those not read yet.
    func readOutcomes(_ keys: Set<String>, through jira: any TeamTracker) async {
        for key in keys where outcomes[key] == nil {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioDemo") {
                outcomes[key] = [TrackerOutcome(id: "1", name: "In Progress", isDone: false), TrackerOutcome(id: "2", name: "Code Review", isDone: false),
                                 TrackerOutcome(id: "3", name: "Done", isDone: true)]
                continue
            }
            #endif
            outcomes[key] = try? await jira.outcomes(of: key)
        }
    }

    #if DEBUG
    /// A team's day, for screenshots: no Jira is asked.
    private func demo(_ team: PeopleTeam) {
        let ann = TeamMember(id: "a1", name: "Anna Petrova"), ivan = TeamMember(id: "i2", name: "Ivan Sokolov"), olga = TeamMember(id: "o3", name: "Olga Kim")
        people = team.members.isEmpty ? [ann, ivan, olga] : team.members
        let url = URL(string: "https://example.atlassian.net/browse/RD-1")!
        let day: (Int) -> Date = { Calendar.current.date(byAdding: .day, value: -$0, to: .now)! }
        issues = [
            TeamIssue(key: "RD-515", summary: "Выгрузка чека продажи подарочного сертификата", status: "In Progress", phase: .inProgress, assignee: ann,
                      priority: "High", type: "Story", project: "RD", updated: day(0), phaseSince: day(9), url: url),
            TeamIssue(key: "RD-490", summary: "CSI. Выгрузка чека в ОРП", status: "Code Review", phase: .inProgress, assignee: ann,
                      priority: "Medium", type: "Task", project: "RD", updated: day(1), phaseSince: day(2), url: url),
            TeamIssue(key: "RD-512", summary: "Сверка Z-отчёта с ОРП", status: "In Progress", phase: .inProgress, assignee: ann,
                      priority: "Medium", type: "Task", project: "RD", updated: day(1), phaseSince: day(1), url: url),
            TeamIssue(key: "RD-520", summary: "Аналитика: оплата двумя сертификатами", status: "Analysis", phase: .inProgress, assignee: olga,
                      priority: "High", type: "Story", project: "RD", updated: day(3), phaseSince: day(6), due: day(1), url: url),
            TeamIssue(key: "RD-521", summary: "Повторная обработка чека — идемпотентность", status: "To Do", phase: .toDo, assignee: ivan,
                      priority: "Low", type: "Bug", project: "RD", updated: day(4), url: url),
            TeamIssue(key: "RD-530", summary: "Цифровой рубль в чеке", status: "To Do", phase: .toDo, assignee: nil,
                      priority: "High", type: "Story", project: "RD", updated: day(0), url: url),
            TeamIssue(key: "SHN-6183", summary: "Каталог: не пересохранять DeliveryAmount", status: "To Do", phase: .toDo, assignee: nil,
                      priority: "Medium", type: "Bug", project: "SHN", updated: day(2), url: url),
        ]
        priorities = ["Highest", "High", "Medium", "Low"]
        let done = TeamIssue(key: "RD-480", summary: "Отчёт по сертификатам", status: "Done", phase: .done, assignee: ivan, project: "RD", url: url)
        let closed = (0..<6).map { TeamIssue(key: "RD-47\($0)", summary: "", status: "Done", phase: .done, assignee: ann, project: "RD", url: url) }
        sprints = [TeamSprint(id: 42, name: "CSI 42", goal: "Подарочные сертификаты в ОРП", start: day(8), end: day(-2),
                              issues: Array(issues.prefix(5)) + [done] + closed)]
        loadedTeam = team
        error = nil
    }
    #endif
}

/// A change the Team page is about to make in Jira, waiting for a yes.
struct TeamChange: Identifiable {
    let id = UUID()
    let question: String
    let keys: [String]
    let run: (any TeamTracker, String) async throws -> Void
}

/// The project's teams of people as Jira has them (the user, 2026-12-14): who has what open, what needs a look —
/// stuck, overdue, nobody's, too much on one person — and the changes made from here: assign, move, priority,
/// comment, one issue or many; an issue goes into the project's work with Take into Work.
struct TeamPage: View {
    let workspace: TaskWorkspace
    let project: Project
    let save: ([PeopleTeam]) -> Void
    let openTask: (ProjectTask.ID) -> Void
    @State private var model = TeamPageModel()
    @State private var chosenTeam: UUID?
    @State private var editing: PeopleTeam?
    @State private var selection: Set<String> = []
    @State private var change: TeamChange?
    @State private var commenting: [String]?
    @State private var comment = ""
    @State private var needsLookOnly = false
    @State private var sprintOnly = false
    @State private var search = ""
    /// The flow between the teams is shown instead of a team.
    @State private var showsFlow = false

    /// The navigator's row of the flow between teams.
    private static let flowRow = UUID(uuidString: "00000000-0000-0000-0000-00000000F10E")!

    /// The project's sources of issues, any tracker's: a team is read and changed through one of them.
    private var sources: [TaskSourceConfig] {
        project.taskSources.filter(TeamTrackers.follows)
    }

    /// The project's teams; the demo's own when it has none.
    private var teams: [PeopleTeam] { team.map { team in project.peopleTeams.isEmpty ? [team] : project.peopleTeams } ?? [] }

    private var team: PeopleTeam? {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo"), project.peopleTeams.isEmpty { return Self.demoTeam }
        #endif
        return project.peopleTeams.first { $0.id == chosenTeam } ?? project.peopleTeams.first
    }

    #if DEBUG
    private static let demoTeam = PeopleTeam(id: UUID(uuidString: "7E4A0000-0000-0000-0000-000000000001")!, name: "Разработка CSI",
                                             groups: ["csi-developers"], projects: ["RD"], stuckDays: 5, workLimit: 2)
    #endif

    private func source(of team: PeopleTeam) -> TaskSourceConfig? {
        // The first source only for a team that names none: one whose source is gone isn't read through another tracker.
        if let id = team.sourceID { return sources.first { $0.id == id } }
        return sources.first
    }

    private func jira(for team: PeopleTeam) throws -> any TeamTracker {
        guard let source = source(of: team) else { throw TaskSourceError("Add a source of issues in Edit Project → Task Sources: the team is read through it.") }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return try JiraTeam(site: "https://example.atlassian.net", email: "demo", token: "demo") }
        #endif
        return try TeamTrackers.tracker(for: source, vault: workspace.vault, mcpServers: project.mcpServers)
    }

    /// The tracker the team's issues are in, by name: Jira, GitLab, YouTrack…
    private func trackerName(of team: PeopleTeam?) -> String {
        team.flatMap(source(of:))?.tracker ?? sources.first?.tracker ?? "Jira"
    }

    /// Whether the team's source is Jira, with its groups, team field and priorities.
    private func isJira(_ team: PeopleTeam?) -> Bool {
        #if DEBUG
        // The demo's team is read from its pretend Jira, whatever the project's sources.
        if UserDefaults.standard.bool(forKey: "StudioDemo"), team != nil { return true }
        #endif
        if case .jira? = team.flatMap(source(of:))?.kind { return true }
        return false
    }

    var body: some View {
        ProjectNavigatorSplit {
            Group {
                if showsFlow, let team, isJira(team) {
                    TeamFlowView(teams: teams, tracker: { try jira(for: TeamFlow.stages(teams).first ?? team) }, trackerName: trackerName(of: team)) { editing = $0 }
                } else if let team {
                    page(team)
                } else {
                    noTeam
                }
            }
            .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
        } navigator: {
            VStack(spacing: 0) {
                NavigatorPanel(title: "Teams (\(teams.count))", symbol: "person.3") {
                    List(selection: Binding(get: { showsFlow ? Self.flowRow : team?.id },
                                            set: { chosen in showsFlow = chosen == Self.flowRow; if chosen != Self.flowRow { chosenTeam = chosen } })) {
                        if let team, isJira(team) {
                            Label("Flow Between Teams", systemImage: "rectangle.split.3x1")
                                .tag(Self.flowRow)
                                .help("Where issues wait between the teams: analysts → developers → review → QA")
                        }
                        ForEach(teams) { team in
                            // Narrow enough for the rows' icon column: person.3 ran into the name.
                            Label { Text(verbatim: team.name) } icon: { Image(systemName: "person.2") }
                                .tag(team.id)
                                .contextMenu {
                                    Button("Edit Team…") { editing = team }
                                    Button("Move Up") { move(team, by: -1) }.disabled(project.peopleTeams.first?.id == team.id)
                                    Button("Move Down") { move(team, by: 1) }.disabled(project.peopleTeams.last?.id == team.id)
                                    Divider()
                                    Button("Remove Team", role: .destructive) { remove(team) }
                                }
                        }
                    }
                }
                ListFoot(remove: team.map { team in { remove(team) } }, removeHelp: "Remove the chosen team from the project") {
                    ListFootAdd.button("Add a team: people, the tracker's groups, a team field") { editing = PeopleTeam(name: "", sourceID: sources.first?.id) }
                }
            }
        }
        .task(id: team?.id) {
            sprintOnly = false
        }
        .task(id: team) {
            selection = []
            guard let team, !team.isEmpty, let jira = try? jira(for: team) else { return }
            if model.loadedTeam != team { model.issues = []; model.outcomes = [:] }
            await model.load(team, through: jira)
        }
        #if DEBUG
        // `-StudioSheet team` opens the team's editor, for screenshots.
        // `-StudioTeamFlow YES` opens the flow between teams.
        .onAppear {
            if UserDefaults.standard.string(forKey: "StudioSheet") == "team" { editing = team }
            if UserDefaults.standard.bool(forKey: "StudioTeamFlow") { showsFlow = true }
        }
        #endif
        .onChange(of: selection) { _, keys in
            guard let team, let jira = try? jira(for: team) else { return }
            Task { await model.readOutcomes(keys, through: jira) }
        }
        .sheet(item: $editing) { edited in
            TeamEditor(team: edited, sources: sources, jira: { try jira(for: $0) }, isJira: { isJira($0) }) { saved in
                var teams = project.peopleTeams
                if let index = teams.firstIndex(where: { $0.id == saved.id }) { teams[index] = saved } else { teams.append(saved) }
                save(teams)
                chosenTeam = saved.id
                showsFlow = false
            }
        }
        .confirmationDialog(Text(verbatim: change?.question ?? ""), isPresented: Binding(get: { change != nil }, set: { if !$0 { change = nil } }),
                            presenting: change) { change in
            Button("Change in \(trackerName(of: team))") { perform(change) }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            Text(verbatim: change.keys.prefix(10).joined(separator: ", ") + (change.keys.count > 10 ? "…" : ""))
        }
        .sheet(isPresented: Binding(get: { commenting != nil }, set: { if !$0 { commenting = nil } })) {
            commentSheet
        }
    }

    // MARK: Page

    private var noTeam: some View {
        ContentUnavailableView {
            Label("No teams yet", systemImage: "person.3")
        } description: {
            Text(sources.isEmpty
                 ? "A team is read through one of the project's sources of issues — Jira, GitHub, GitLab, Linear, YouTrack, OpenProject, Redmine: add one in Edit Project → Task Sources first."
                 : "A team follows its people's issues in the tracker — picked by hand, or in Jira from its groups or by the team field — and the unassigned ones in its projects.")
        } actions: {
            if !sources.isEmpty { Button("Add a Team…") { editing = PeopleTeam(name: "", sourceID: sources.first?.id) } }
        }
    }

    @ViewBuilder private func page(_ team: PeopleTeam) -> some View {
        VStack(spacing: 0) {
            header(team)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if !model.sprints.isEmpty, model.loadedTeam?.id == team.id {
                ForEach(model.sprints) { sprint in sprintStrip(sprint) }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if let error = model.error {
                ConnectionUnreachable(name: trackerName(of: team), message: error, hint: "Check the source's token in Edit Project → Task Sources.") {
                    Task { if let jira = try? jira(for: team) { await model.load(team, through: jira) } }
                }
            } else if team.isEmpty {
                ContentUnavailableView {
                    Label("Whose issues?", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text(isJira(team) ? "Add people, Jira groups, a team field or projects whose unassigned issues the team picks up."
                         : "Add people, or projects whose unassigned issues the team picks up.")
                } actions: {
                    Button("Edit Team…") { editing = team }
                }
            } else if model.issues.isEmpty && model.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                board(team)
                if canAssign(team) {
                    let keys = model.issues.filter { selection.contains($0.key) && shown($0, in: team) }.map(\.key).sorted()
                    HStack {
                        Text("Select issues to assign or reassign").foregroundStyle(.secondary)
                        Spacer()
                        assignmentMenu(keys).fixedSize()
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .studioGlassBar()
                }
            }
        }
    }

    private func header(_ team: PeopleTeam) -> some View {
        let all = model.issues.map { TeamBoard.signals(of: $0, in: team) }
        let stuck = all.filter { $0.stuckDays != nil }.count, overdue = all.filter(\.overdue).count, nobody = all.filter(\.unassigned).count
        let over = TeamBoard.lanes(model.issues, people: model.people).filter { $0.member != nil && $0.inProgress > team.workLimit }
        return HStack(spacing: 10) {
            Image(systemName: "person.3.fill").foregroundStyle(StudioColor.accent)
            Text(verbatim: team.name).font(.headline)
            Text("\(model.issues.count) open").foregroundStyle(.secondary).monospacedDigit()
            signalChip("clock.badge.exclamationmark", stuck, "stuck", StudioColor.waiting)
            signalChip("calendar.badge.exclamationmark", overdue, "overdue", StudioColor.failure)
            signalChip("person.crop.circle.badge.questionmark", nobody, "nobody's", StudioColor.accent)
            if !over.isEmpty {
                signalChip("exclamationmark.triangle", over.count, "over the limit", StudioColor.failure)
                    .help(Text(verbatim: over.compactMap { $0.member?.name }.joined(separator: ", ")))
            }
            Spacer(minLength: 8)
            if let busy = model.busy {
                ProgressView().controlSize(.small)
                Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if model.isLoading {
                ProgressView().controlSize(.small)
            }
            Toggle(isOn: $needsLookOnly) { Label("Needs a Look", systemImage: "exclamationmark.circle") }
                .toggleStyle(.button)
                .fixedSize()
                .help("Only what is stuck, overdue or nobody's")
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                TextField("Issue or assignee", text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 7)
            .frame(width: 180, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            Button { Task { if let jira = try? jira(for: team) { await model.load(team, through: jira) } } } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Read the team's issues again")
            Button("Edit Team…") { editing = team }
        }
        .font(.callout)
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .studioGlassBar()
    }

    @ViewBuilder private func signalChip(_ symbol: String, _ count: Int, _ label: LocalizedStringKey, _ color: Color) -> some View {
        if count > 0 {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                Text(verbatim: "\(count)").monospacedDigit()
                Text(label)
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
        }
    }

    /// An open sprint: its time, how much is done and whether the work keeps up; Sprint Only narrows the board to it.
    private func sprintStrip(_ sprint: TeamSprint) -> some View {
        let progress = TeamSprints.progress(of: sprint)
        return HStack(spacing: 8) {
            Image(systemName: "flag.checkered").foregroundStyle(.secondary)
            Text(verbatim: sprint.name).font(.callout.weight(.semibold))
            if let end = sprint.end, let left = progress.daysLeft {
                Group {
                    if left < 0 { Text("ended \(end, format: .dateTime.day().month())") }
                    else if left == 0 { Text("ends today") }
                    else { Text("ends \(end, format: .dateTime.day().month()), \(left) d left") }
                }
                .foregroundStyle(.secondary)
            }
            ProgressView(value: progress.doneShare).frame(width: 110).tint(progress.behind ? StudioColor.waiting : StudioColor.success)
            Text("\(progress.done) of \(progress.total) done · \(progress.inProgress) in progress · \(progress.toDo) not started")
                .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            if progress.behind {
                Text("Behind")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.waiting)
                    .padding(.horizontal, 6)
                    .background(Capsule().fill(StudioColor.waiting.opacity(0.14)))
                    .help("Less is done than the time gone, or work isn't started in its last days")
            }
            Spacer(minLength: 8)
            Toggle(isOn: $sprintOnly) { Label("Sprint Only", systemImage: "line.3.horizontal.decrease") }
                .toggleStyle(.button)
                .fixedSize()
                .help("Only the issues of the open sprints")
        }
        .font(.callout)
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .help(Text(verbatim: sprint.goal ?? ""))
    }

    private func shown(_ issue: TeamIssue, in team: PeopleTeam) -> Bool {
        if needsLookOnly, TeamBoard.signals(of: issue, in: team).isEmpty { return false }
        if sprintOnly, !model.sprints.isEmpty, !model.sprints.contains(where: { $0.issues.contains { $0.key == issue.key } }) { return false }
        return issue.matchesTeamSearch(search)
    }

    private func board(_ team: PeopleTeam) -> some View {
        List(selection: $selection) {
            ForEach(TeamBoard.lanes(model.issues, people: model.people)) { lane in
                let issues = lane.issues.filter { shown($0, in: team) }
                if !issues.isEmpty || (!needsLookOnly && !sprintOnly && search.isEmpty) {
                    Section {
                        ForEach(issues) { issue in row(issue, team: team).tag(issue.key) }
                        if issues.isEmpty {
                            Text("Nothing open").font(.callout).foregroundStyle(.tertiary)
                        }
                    } header: {
                        laneHeader(lane, team: team)
                    }
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { keys in
            actions(Array(keys).sorted(), team: team)
        } primaryAction: { keys in
            for key in keys { if let issue = model.issues.first(where: { $0.key == key }) { NSWorkspace.shared.open(issue.url) } }
        }
    }

    private func laneHeader(_ lane: TeamLane, team: PeopleTeam) -> some View {
        HStack(spacing: 6) {
            Image(systemName: lane.member == nil ? "person.crop.circle.badge.questionmark" : "person.crop.circle")
                .foregroundStyle(lane.member == nil ? StudioColor.accent : .secondary)
            Text(verbatim: lane.member?.name ?? String(localized: "Nobody's")).font(.callout.weight(.semibold)).foregroundStyle(.primary)
            Text("\(lane.inProgress) in progress · \(lane.issues.count - lane.inProgress) to do")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if lane.member != nil, lane.inProgress > team.workLimit {
                Text("over the limit of \(team.workLimit)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(StudioColor.failure)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(StudioColor.failure.opacity(0.14)))
            }
            if lane.member != nil, !team.members.contains(where: { $0.id == lane.member?.id }), !model.people.contains(where: { $0.id == lane.member?.id }) {
                Text("by the team field").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func row(_ issue: TeamIssue, team: PeopleTeam) -> some View {
        let signals = TeamBoard.signals(of: issue, in: team)
        return HStack(spacing: 8) {
            Text(verbatim: issue.key)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .leading)
            Text(verbatim: issue.summary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            if let days = signals.stuckDays {
                Label("\(days) d", systemImage: "clock.badge.exclamationmark")
                    .font(.caption).foregroundStyle(StudioColor.waiting)
                    .help("In progress for \(days) days, the team's limit is \(team.stuckDays)")
            }
            if signals.overdue, let due = issue.due {
                Label { Text(due, format: .dateTime.day().month()) } icon: { Image(systemName: "calendar.badge.exclamationmark") }
                    .font(.caption).foregroundStyle(StudioColor.failure)
                    .help("Past its due date")
            }
            if let priority = issue.priority {
                Text(verbatim: priority).font(.caption).foregroundStyle(priorityColor(priority))
            }
            Text(verbatim: issue.status)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(phaseColor(issue.phase).opacity(0.16)))
                .foregroundStyle(phaseColor(issue.phase))
        }
        .help(Text(verbatim: [issue.type, issue.project].compactMap { $0 }.joined(separator: " · ")))
    }

    private func phaseColor(_ phase: TrackerPhase?) -> Color {
        switch phase {
        case .inProgress: StudioColor.accent
        case .done: StudioColor.success
        default: .secondary
        }
    }

    private func priorityColor(_ name: String) -> Color {
        let lower = name.lowercased()
        if lower.contains("highest") || lower.contains("blocker") || lower.contains("critical") { return StudioColor.failure }
        if lower.contains("high") { return StudioColor.waiting }
        return .secondary
    }

    // MARK: Actions

    private func assignmentMenu(_ keys: [String]) -> some View {
        Menu(keys.count > 1 ? String(localized: "Assign \(keys.count) to") : String(localized: "Assign to")) {
            ForEach(model.people) { person in
                let issues = model.issues.filter { $0.assignee?.id == person.id }
                let active = issues.filter { $0.phase == .inProgress }.count
                Button { ask(String(localized: "Assign \(keys.count) issues to \(person.name)?"), keys) { try await $0.assign($1, to: person) } } label: {
                    Text("\(person.name) · \(active) in progress · \(issues.count - active) to do")
                }
            }
            Divider()
            Button("Nobody") { ask(String(localized: "Take \(keys.count) issues off whoever has them?"), keys) { try await $0.assign($1, to: nil) } }
        }
        .disabled(keys.isEmpty || model.busy != nil || model.isLoading || model.loadedTeam != team)
    }

    @ViewBuilder private func actions(_ keys: [String], team: PeopleTeam) -> some View {
        if !keys.isEmpty {
            let many = keys.count > 1
            Button(many ? String(localized: "Take \(keys.count) into Work") : String(localized: "Take into Work")) { take(keys, team: team) }
            Divider()
            if canAssign(team) {
                assignmentMenu(keys)
            }
            Menu(many ? String(localized: "Move \(keys.count) to") : String(localized: "Move to")) {
                let shared = TeamBoard.sharedOutcomes(keys.map { model.outcomes[$0] ?? [] })
                if keys.contains(where: { model.outcomes[$0] == nil }) {
                    Text("Reading the moves…")
                } else if shared.isEmpty {
                    Text("No move all of them offer")
                }
                ForEach(shared, id: \.self) { name in
                    Button(name) {
                        ask(String(localized: "Move \(keys.count) issues: \(name)?"), keys) { jira, key in
                            guard let outcome = try await jira.outcomes(of: key).first(where: { $0.name == name }) else {
                                throw TaskSourceError("\(key) no longer offers \(name).")
                            }
                            try await jira.move(key, to: outcome)
                        }
                    }
                }
            }
            if !model.priorities.isEmpty {
            Menu("Priority") {
                ForEach(model.priorities, id: \.self) { name in
                    Button(name) { ask(String(localized: "Set the priority of \(keys.count) issues to \(name)?"), keys) { try await $0.setPriority($1, to: name) } }
                }
            }
            }
            Button("Comment…") { comment = ""; commenting = keys }
            Divider()
            Button(many ? String(localized: "Open \(keys.count) in \(trackerName(of: team))") : String(localized: "Open in \(trackerName(of: team))")) {
                for key in keys { if let issue = model.issues.first(where: { $0.key == key }) { NSWorkspace.shared.open(issue.url) } }
            }
            Button("Copy Keys") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(keys.joined(separator: " "), forType: .string)
            }
        }
    }

    /// Whether the team's tracker gives issues to people from here.
    private func canAssign(_ team: PeopleTeam) -> Bool {
        model.loadedTeam == team && model.supportsAssignment
    }

    private func ask(_ question: String, _ keys: [String], run: @escaping (any TeamTracker, String) async throws -> Void) {
        change = TeamChange(question: question, keys: keys, run: run)
    }

    private func perform(_ change: TeamChange) {
        guard let team, let jira = try? jira(for: team) else { return }
        Task {
            var failed: [String] = []
            for (index, key) in change.keys.enumerated() {
                model.busy = String(localized: "Changing \(index + 1) of \(change.keys.count)…")
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "StudioDemo") { continue }
                #endif
                do { try await change.run(jira, key) } catch { failed.append("\(key): \(error.localizedDescription)") }
            }
            model.busy = nil
            model.outcomes = [:]
            await model.load(team, through: jira)
            if !failed.isEmpty { model.error = failed.joined(separator: "\n") }
        }
    }

    /// Each issue becomes a task of the project, through the team's source; one opens it.
    private func take(_ keys: [String], team: PeopleTeam) {
        guard let source = source(of: team), let jira = try? jira(for: team) else { return }
        Task {
            var taken: [ProjectTask] = []
            for key in keys {
                model.busy = String(localized: "Taking \(key) into work…")
                if let item = try? await jira.item(key), let task = workspace.takeIntoWork(item, from: source) { taken.append(task) }
            }
            model.busy = nil
            if keys.count == 1, let task = taken.first { openTask(task.id) }
        }
    }

    private var commentSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Comment on \(commenting?.joined(separator: ", ") ?? "")").font(.headline).lineLimit(2)
            TextEditor(text: $comment)
                .font(.body)
                .frame(minHeight: 140)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            Text("Markdown: **bold**, `code`, lists and links go to the tracker as such.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { commenting = nil }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Send") {
                    let keys = commenting ?? [], text = comment
                    commenting = nil
                    ask(String(localized: "Comment on \(keys.count) issues in \(trackerName(of: team))?"), keys) { try await $0.comment($1, text) }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 520)
    }

    /// The flow goes in the order of the teams.
    private func move(_ team: PeopleTeam, by offset: Int) {
        var teams = project.peopleTeams
        guard let index = teams.firstIndex(where: { $0.id == team.id }), teams.indices.contains(index + offset) else { return }
        teams.swapAt(index, index + offset)
        save(teams)
    }

    private func remove(_ team: PeopleTeam) {
        save(project.peopleTeams.filter { $0.id != team.id })
        if chosenTeam == team.id { chosenTeam = nil }
    }
}

/// A team's people and what makes an issue its own: people picked from Jira, Jira groups, the team field, and the
/// projects whose unassigned issues it picks up; then when an issue is stuck and how much is too much.
struct TeamEditor: View {
    @State var team: PeopleTeam
    let sources: [TaskSourceConfig]
    let jira: (PeopleTeam) throws -> any TeamTracker
    /// Whether the team's chosen source is Jira's: groups and a team field make teams only there.
    let isJira: (PeopleTeam) -> Bool
    let save: (PeopleTeam) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var personQuery = ""
    @State private var foundPeople: [TeamMember] = []
    @State private var groupQuery = ""
    @State private var foundGroups: [String] = []
    @State private var fieldValue = ""
    @State private var fieldName = "Team[Team]"
    @State private var projects = ""
    @State private var waitStatuses = ""
    @State private var workStatuses = ""
    /// The tracker's statuses of the team's projects, to add with a click.
    @State private var knownStatuses: [String] = []
    @State private var problem: String?
    /// People on the projects' recent issues, to add with a click.
    @State private var suggested: [TeamMember] = []
    @State private var loadingSuggested = false
    @State private var showsAllSuggested = false
    /// Narrows the people from recent issues: any part of a name or email, in either alphabet.
    @State private var suggestedFilter = ""
    /// What the last search was for, while it runs and after: "Searching…", or nobody found.
    @State private var searchingPeople = false
    @State private var searchedPeople = ""
    @State private var searchingGroups = false
    @State private var searchedGroups = ""
    @State private var peopleSearch: Task<Void, Never>?
    @State private var groupSearch: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(team.name.isEmpty ? "New Team" : "Edit \(team.name)").font(.title3.bold()).padding([.horizontal, .top], 18)
            Form {
                TextField("Name", text: $team.name, prompt: Text("Developers, Analysts, QA…"))
                if sources.count > 1 {
                    Picker("Read through", selection: $team.sourceID) {
                        ForEach(sources) { source in Text(verbatim: source.place).tag(Optional(source.id)) }
                    }
                }
                Section("People") {
                    ForEach(team.members) { person in
                        HStack {
                            Text(verbatim: person.name)
                            if let email = person.email { Text(verbatim: email).foregroundStyle(.secondary) }
                            Spacer()
                            Button { team.members.removeAll { $0.id == person.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove")
                        }
                    }
                    HStack {
                        TextField("Find a person", text: $personQuery, prompt: Text("Any part of a name or email, in Latin or Cyrillic"))
                            .onSubmit { findPeople(now: true) }
                            .onChange(of: personQuery) { findPeople() }
                        if searchingPeople { ProgressView().controlSize(.small) }
                    }
                    ForEach(foundPeople.filter { found in !team.members.contains { $0.id == found.id } }) { person in
                        addPersonButton(person)
                    }
                    if !searchingPeople, !searchedPeople.isEmpty, searchedPeople == personQuery, foundPeople.isEmpty {
                        Text("Nobody found for “\(searchedPeople)”. Try another part of the name, or the email.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    let outside = suggested.filter { person in !team.members.contains { $0.id == person.id } }
                    let filter = suggestedFilter.trimmingCharacters(in: .whitespaces)
                    let shown = filter.isEmpty ? outside : outside.filter { JiraTeam.person($0, matches: filter) }
                    if outside.count > 10 || !filter.isEmpty {
                        TextField("Filter", text: $suggestedFilter, prompt: Text("Any part of a name or email, in Latin or Cyrillic"))
                    }
                    if !filter.isEmpty, shown.isEmpty, !outside.isEmpty {
                        Text("Nobody from the recent issues matches “\(filter)”.").font(.callout).foregroundStyle(.secondary)
                    }
                    if loadingSuggested {
                        HStack { ProgressView().controlSize(.small); Text("Reading who works on the projects’ issues…").foregroundStyle(.secondary) }
                    } else if outside.isEmpty {
                        Text(suggested.isEmpty ? "Nobody on the projects’ issues of the last two months." : "Everyone from the recent issues is in the team.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    // A filtered list shows whole: it is what was looked for.
                    ForEach(showsAllSuggested || !filter.isEmpty ? shown : Array(shown.prefix(10))) { person in
                        addPersonButton(person)
                    }
                    if shown.count > 10, filter.isEmpty {
                        Button(showsAllSuggested ? "Fewer" : "All \(shown.count)") { showsAllSuggested.toggle() }
                            .buttonStyle(.link)
                    }
                } header: {
                    HStack {
                        Text("From recent issues")
                        Spacer()
                        Button("Read Again") { loadSuggested() }.buttonStyle(.link).font(.caption)
                    }
                } footer: {
                    Text("Who has or opened issues of the team’s projects in the last two months, most active first; of all the projects you see when none are named below.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if isJira(team) {
                Section("Jira groups") {
                    ForEach(team.groups, id: \.self) { group in
                        HStack {
                            Text(verbatim: group)
                            Spacer()
                            Button { team.groups.removeAll { $0 == group } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove")
                        }
                    }
                    HStack {
                        TextField("Find a group", text: $groupQuery, prompt: Text("Part of its name"))
                            .onSubmit { findGroups(now: true) }
                            .onChange(of: groupQuery) { findGroups() }
                        if searchingGroups { ProgressView().controlSize(.small) }
                    }
                    ForEach(foundGroups.filter { !team.groups.contains($0) }, id: \.self) { group in
                        Button { team.groups.append(group) } label: { Label { Text(verbatim: group) } icon: { Image(systemName: "plus.circle") } }
                            .buttonStyle(.borderless)
                    }
                    if !searchingGroups, !searchedGroups.isEmpty, searchedGroups == groupQuery, foundGroups.isEmpty {
                        Text("No group’s name holds “\(searchedGroups)”.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextField("Field", text: $fieldName, prompt: Text(verbatim: "Team[Team]"))
                    TextField("Value", text: $fieldValue, prompt: Text("The team's id, or the option chosen in a custom field"))
                } header: {
                    Text("Team field")
                } footer: {
                    Text("Issues whose field has this value are the team's, whoever has them. Leave the value empty to not use it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                }
                Section {
                    TextField("Projects", text: $projects, prompt: Text(isJira(team) ? "RD, SHN" : "group/app, OPS"))
                } header: {
                    Text("Unassigned issues of the projects")
                } footer: {
                    Text("Their issues nobody has show in the team's Nobody's row, to be given out.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Needs a look") {
                    Stepper("Stuck after \(team.stuckDays) days in progress", value: $team.stuckDays, in: 1...60)
                    Stepper("Too much: more than \(team.workLimit) in progress on one person", value: $team.workLimit, in: 1...20)
                }
                if isJira(team) {
                Section {
                    statusRow("Waits for the team in", text: $waitStatuses, prompt: "Ready for QA")
                    statusRow("The team works in", text: $workStatuses, prompt: "Testing")
                } header: {
                    Text("In the flow between teams")
                } footer: {
                    Text("Statuses, separated by commas. Flow Between Teams on the Team page shows, in the order of the teams, what waits for each and where the queue builds up.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                }
            }
            .formStyle(.grouped)
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure).padding(.horizontal, 18)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save") {
                    var saved = team
                    saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = fieldValue.trimmingCharacters(in: .whitespaces)
                    saved.teamField = value.isEmpty ? nil : TeamFieldMatch(field: fieldName.trimmingCharacters(in: .whitespaces).isEmpty ? "Team[Team]" : fieldName, value: value)
                    saved.projects = projectKeys
                    saved.waitStatuses = Self.statuses(waitStatuses)
                    saved.workStatuses = Self.statuses(workStatuses)
                    save(saved)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(team.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(18)
        }
        .frame(width: 560, height: 680)
        .onAppear {
            fieldName = team.teamField?.field ?? "Team[Team]"
            fieldValue = team.teamField?.value ?? ""
            projects = team.projects.joined(separator: ", ")
            waitStatuses = team.waitStatuses.joined(separator: ", ")
            workStatuses = team.workStatuses.joined(separator: ", ")
            loadSuggested()
            loadStatuses()
        }
    }

    /// Statuses hold spaces: they are parted by commas only.
    static func statuses(_ text: String) -> [String] {
        TeamFlow.unique(text.split(separator: ",").map(String.init))
    }

    private func statusRow(_ title: LocalizedStringKey, text: Binding<String>, prompt: String) -> some View {
        HStack {
            TextField(title, text: text, prompt: Text(verbatim: prompt))
            Menu {
                let chosen = Set(Self.statuses(waitStatuses + "," + workStatuses).map { $0.lowercased() })
                ForEach(knownStatuses.filter { !chosen.contains($0.lowercased()) }, id: \.self) { name in
                    Button(name) { text.wrappedValue = (Self.statuses(text.wrappedValue) + [name]).joined(separator: ", ") }
                }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(knownStatuses.isEmpty)
            .help("Add one of the tracker's statuses")
        }
    }

    private func loadStatuses() {
        guard isJira(team) else { return }
        let keys = projectKeys
        Task { knownStatuses = (try? await jira(team).statuses(in: keys)) ?? [] }
    }

    /// Jira's keys in capitals; other trackers' projects — `group/app`, an identifier — as typed.
    private var projectKeys: [String] {
        projects.split(whereSeparator: { $0 == "," || $0 == " " }).map { isJira(team) ? $0.uppercased() : String($0) }
    }

    private func addPersonButton(_ person: TeamMember) -> some View {
        Button { team.members.append(person) } label: {
            Label {
                HStack {
                    Text(verbatim: person.name)
                    if let email = person.email { Text(verbatim: email).foregroundStyle(.secondary) }
                }
            } icon: { Image(systemName: "plus.circle") }
        }
        .buttonStyle(.borderless)
    }

    private func loadSuggested() {
        loadingSuggested = true
        let keys = projectKeys
        Task {
            defer { loadingSuggested = false }
            do {
                suggested = try await jira(team).recentPeople(in: keys)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Searches a moment after typing stops, not on every letter; the field shows it working and what it found.
    private func findPeople(now: Bool = false) {
        peopleSearch?.cancel()
        let query = personQuery.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2 else { foundPeople = []; searchedPeople = ""; searchingPeople = false; return }
        let keys = projectKeys, known = suggested
        peopleSearch = Task {
            if !now { guard (try? await Task.sleep(for: .milliseconds(350))) != nil else { return } }
            searchingPeople = true
            defer { if query == personQuery.trimmingCharacters(in: .whitespaces) { searchingPeople = false } }
            do {
                let found = try await jira(team).people(matching: query, projects: keys, known: known)
                guard !Task.isCancelled, query == personQuery.trimmingCharacters(in: .whitespaces) else { return }
                foundPeople = found
                searchedPeople = personQuery
                problem = nil
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
            }
        }
    }

    private func findGroups(now: Bool = false) {
        groupSearch?.cancel()
        let query = groupQuery.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2 else { foundGroups = []; searchedGroups = ""; searchingGroups = false; return }
        groupSearch = Task {
            if !now { guard (try? await Task.sleep(for: .milliseconds(350))) != nil else { return } }
            searchingGroups = true
            defer { if query == groupQuery.trimmingCharacters(in: .whitespaces) { searchingGroups = false } }
            do {
                let found = try await jira(team).groups(matching: query)
                guard !Task.isCancelled, query == groupQuery.trimmingCharacters(in: .whitespaces) else { return }
                foundGroups = found
                searchedGroups = groupQuery
                problem = nil
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
            }
        }
    }
}
