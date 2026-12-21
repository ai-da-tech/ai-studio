import Store
import SwiftUI

/// Edit Project → Automations: what agents look into in this project on their own — at a time of day or again and
/// again — the same ones Agents → Automations lists under the project's name (the user, 2026-12-14: a command a
/// project repeats is set in the project).
struct ProjectAutomationsSection: View {
    let project: Project
    let projects: ProjectList
    let automations: Automations
    @State private var editing: Automation?

    private var own: [Automation] { automations.automations.filter { $0.projectID == project.id } }

    var body: some View {
        Section {
            if own.isEmpty {
                Text("Nothing repeats in this project yet.").foregroundStyle(.secondary)
            }
            ForEach(own) { automation in
                AutomationCard(automation: automation, automations: automations, project: project, showsProject: false) { editing = automation }
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            Menu {
                Button("Repeatedly…") { editing = draft(.every(minutes: 60)) }
                Button("At a time of day…") { editing = draft(.daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])) }
                // A team of people's own: read through `team_board` (the user's Jira team mode, stage 3).
                ForEach(project.peopleTeams) { team in
                    Section(String(localized: "Team “\(team.name)”")) {
                        ForEach(TeamAutomation.allCases, id: \.self) { kind in
                            Button(kind.title) { editing = teamDraft(kind, team) }
                        }
                    }
                }
            } label: {
                Label("Add Automation", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } header: {
            Text("Automations")
        } footer: {
            Text("A question or a check an agent of this project runs on its own while AI Studio is open: is the build green, what came into the queue, what changed overnight. It only looks — in the plan mode — and its answer lands in the Feed. Saved at once, apart from the rest of this window; all projects’ automations are on Agents → Automations.")
        }
        .sheet(item: $editing) { automation in
            AutomationSheet(automation: automation, projects: projects, ofProject: true) { saved in
                if let saved { automations.save(saved) }
                editing = nil
            }
        }
        #if DEBUG
        // `-StudioSheet projectAutomation` opens a new repeated one, for screenshots.
        .onAppear { if DebugSheet.wants("projectAutomation") { editing = draft(.every(minutes: 60)) } }
        #endif
    }

    private func draft(_ trigger: Automation.Trigger) -> Automation {
        Automation(name: "", trigger: trigger, projectID: project.id, agentID: TaskWorkspace.agents(of: project).first?.id ?? "default", prompt: "")
    }

    private func teamDraft(_ kind: TeamAutomation, _ team: PeopleTeam) -> Automation {
        Automation(name: kind.name(team.name), trigger: kind.trigger, projectID: project.id,
                   agentID: TaskWorkspace.agents(of: project).first?.id ?? "default", prompt: kind.prompt(team.name))
    }
}

/// What a team of people's automations ask, ready to change before saving: the morning stand-up, the week's
/// summary, and a watch that puts what needs a look into the Inbox (`flag_for_user`).
enum TeamAutomation: CaseIterable {
    case standUp, weekly, watch

    var title: LocalizedStringKey {
        switch self {
        case .standUp: "Morning Stand-up…"
        case .weekly: "Weekly Summary…"
        case .watch: "Watch What Needs a Look…"
        }
    }

    func name(_ team: String) -> String {
        switch self {
        case .standUp: String(localized: "Stand-up: \(team)")
        case .weekly: String(localized: "Week: \(team)")
        case .watch: String(localized: "Needs a look: \(team)")
        }
    }

    var trigger: Automation.Trigger {
        switch self {
        case .standUp: .daily(hour: 9, minute: 30, weekdays: [2, 3, 4, 5, 6])
        case .weekly: .daily(hour: 17, minute: 0, weekdays: [6])
        case .watch: .every(minutes: 120)
        }
    }

    /// Written for the agent, in English as its tools are; it answers in the user's language.
    func prompt(_ team: String) -> String {
        switch self {
        case .standUp:
            "Morning stand-up of the team “\(team)”: read it with team_board. For each person, a line on what they have in progress and what is next; then what needs a look — stuck, overdue, unassigned, anyone over the limit. If the team is in an open sprint (team_board, view sprint), one line on whether it keeps up."
        case .weekly:
            "Weekly summary of the team “\(team)”: read it with team_board (everything, then workload). Where the team stands: how much is open and in progress, who has too much and who has room, what is stuck or overdue and since when, what nobody has. Then the open sprint (view sprint): done against the time gone, what may not make it. If team_flow is there, where issues wait between the teams and where the queue builds up. End with the three things worth doing first next week."
        case .watch:
            "Look at the team “\(team)” with team_board, view stuck, then unassigned. If an issue is stuck, overdue or has nobody, or someone is over the limit, call flag_for_user with one line on what, and list those issues. Otherwise answer only “Nothing needs a look”."
        }
    }
}

/// Edit Project → Automations, under the scenarios: what a server does for this project on its own at a set time —
/// a deploy at night with its check and its way back (the user, 2026-12-14).
struct ProjectServerJobsSection: View {
    let project: Project
    let projects: ProjectList
    let jobs: ServerJobs
    @State private var editing: ServerJob?

    var body: some View {
        Section {
            if jobs.jobs(of: project.id).isEmpty {
                Text("No server has a job of this project.").foregroundStyle(.secondary)
            }
            ForEach(jobs.jobs(of: project.id)) { job in
                ServerJobCard(job: job, jobs: jobs) { editing = $0 }
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            Button { editing = .draft(for: project) } label: { Label("Schedule a Server Job…", systemImage: "plus") }
                .buttonStyle(.borderless)
        } header: {
            Text("On a Server, Without This Mac")
        } footer: {
            Text("A deploy at night: the server runs your command at the time, checks that it worked, and goes back to the last version if it didn’t. AI Studio hands it over now and reads how it went when it is next open; the answer is in the Feed too.")
        }
        .sheet(item: $editing) { job in
            ServerJobSheet(job: job, jobs: jobs, projects: projects) { editing = nil }
        }
        #if DEBUG
        // `-StudioSheet serverJob` opens a new job, for screenshots.
        .onAppear { if DebugSheet.wants("serverJob") { editing = .draft(for: project) } }
        #endif
    }
}
