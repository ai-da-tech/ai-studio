import Environments
import Store
import StudioArt
import SwiftUI

extension UnattendedJobState {
    var color: Color {
        switch self {
        case .scheduled, .cancelled: .secondary
        case .running, .rollingBack: StudioColor.accent
        case .succeeded: StudioColor.success
        case .rolledBack: StudioColor.waiting
        case .rollbackFailed, .failed, .missed: StudioColor.failure
        }
    }
}

/// A server job as a card, beside the automations: what, where and when, and how it went.
struct ServerJobCard: View {
    let job: ServerJob
    let jobs: ServerJobs
    /// Makes a new job from this one's commands.
    let again: (ServerJob) -> Void
    @State private var showsLog = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "moon.stars")
                    .foregroundStyle(StudioColor.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: job.name).font(.body.weight(.medium))
                    HStack(spacing: 4) {
                        Text(verbatim: job.server)
                        Text(verbatim: "·")
                        Text(job.runAt, format: .dateTime.day().month().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if jobs.busy.contains(job.id) { ProgressView().controlSize(.small) }
                if job.state == "scheduling" { Text("Confirming schedule…") }
                if let state = job.jobState {
                    HStack(spacing: 6) {
                        Circle().fill(state.color).frame(width: 8, height: 8)
                        Text(verbatim: state.title)
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(state.color.opacity(0.14), in: Capsule())
                }
                Menu {
                    actions
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More")
            }
            if let text = problem ?? job.problem ?? jobs.errorMessage {
                Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .padding(.leading, 32)
            } else if let state = job.jobState, state.isFinal, state != .cancelled {
                Text(verbatim: "\(job.server) \(state.sentence)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 32)
            } else if job.jobState == .scheduled, let scheduler = job.jobScheduler {
                Text(verbatim: scheduler.note)
                    .font(.caption)
                    .foregroundStyle(scheduler.survivesRestart ? AnyShapeStyle(.secondary) : AnyShapeStyle(StudioColor.waiting))
                    .padding(.leading, 32)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu { actions }
        .sheet(isPresented: $showsLog) { ServerJobLogSheet(job: jobs.jobs.first { $0.id == job.id } ?? job, jobs: jobs) { showsLog = false } }
    }

    @ViewBuilder private var actions: some View {
        Button("Show What It Did…") { showsLog = true }
        Button("Ask the Server Now") { Task { await jobs.check(job) } }
            .disabled(!job.canCheck || job.jobState == .cancelled)
        Divider()
        if job.jobState == .scheduled {
            Button("Cancel on the Server") { Task { problem = await jobs.cancel(job) } }
        }
        Button("Schedule Again…") { again(job.again()) }
        if job.isOver || !job.canCheck {
            Divider()
            Button("Remove", role: .destructive) { jobs.remove(job) }
        }
    }
}

/// What a job's commands are and what they printed on the server.
struct ServerJobLogSheet: View {
    let job: ServerJob
    let jobs: ServerJobs
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Server Job", subtitle: "What it runs, and what the server said of it")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Text(verbatim: job.name).font(.headline)
                        if let state = job.jobState { Text(verbatim: state.title).foregroundStyle(state.color) }
                        Spacer()
                        if let checked = job.checkedAt {
                            Text("Asked \(checked.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Text(verbatim: "\(job.server) · \(job.folder) · \(job.runAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                    command("Deploy", job.deploy)
                    if !job.check.isEmpty { command("Check", job.check) }
                    if !job.rollback.isEmpty { command("Rollback", job.rollback) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Output").font(.subheadline.weight(.medium))
                        Text(verbatim: job.log.isEmpty ? String(localized: "Nothing yet.") : job.log)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(job.log.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Button("Ask the Server Now") { Task { await jobs.check(job) } }
                    .disabled(!job.canCheck || jobs.busy.contains(job.id))
                if jobs.busy.contains(job.id) { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done", action: close).buttonStyle(.glass).keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 680, height: 620)
    }

    private func command(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium))
            Text(verbatim: text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// Making a server job: the server, the time and the three commands. Scheduling it puts it on the server at once.
struct ServerJobSheet: View {
    @State var job: ServerJob
    let jobs: ServerJobs
    let projects: ProjectList
    let finish: () -> Void
    @State private var problem: String?
    @State private var working = false

    /// The SSH servers AI Studio knows — the projects' and `~/.ssh/config`'s — as the Servers page lists them.
    private var servers: [ServerEntry] { ServersModel().servers(projects: projects.projects).filter { $0.name != ServerBrowser.thisMac } }

    private var ready: Bool {
        !job.name.trimmingCharacters(in: .whitespaces).isEmpty && !job.server.isEmpty && !job.deploy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Server Job", subtitle: "A server runs it on its own at the time — this Mac may be off — checks it, and goes back if it failed")
            Divider()
            Form {
                Section {
                    TextField("Name", text: $job.name, prompt: Text("Release 2.4 to production"))
                    Picker("Server", selection: Binding(get: { job.server }, set: { name in
                        job.server = name
                        job.login = servers.first { $0.name == name }?.login
                    })) {
                        if job.server.isEmpty { Text("Choose…").tag("") }
                        ForEach(servers) { server in
                            Text(verbatim: server.detail.map { "\(server.name) — \($0)" } ?? server.name).tag(server.name)
                        }
                    }
                    TextField("Folder", text: $job.folder, prompt: Text(verbatim: "~/deploy"))
                        .help("Where the commands run on the server; ~/ is its home")
                    DatePicker("When", selection: $job.runAt, in: Date.now...)
                } footer: {
                    Text("The time is this Mac’s; the server starts the job at that moment by its own clock. Servers come from the Servers page: your projects’ SSH hosts and ~/.ssh/config.")
                }
                Section {
                    field("Deploy", text: $job.deploy, prompt: "ansible-playbook -i prod site.yml -e version=2.4", lines: 2...6)
                    field("Check", text: $job.check, prompt: "curl -fsS https://example.com/health", lines: 1...4)
                    field("Rollback", text: $job.rollback, prompt: "ansible-playbook -i prod site.yml -e version=2.3", lines: 1...6)
                    LabeledContent("Check tries") {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(job.checkTries)").monospacedDigit()
                            Stepper("Check tries", value: $job.checkTries, in: 1...60).labelsHidden()
                        }
                    }
                    LabeledContent("Seconds between tries") {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(job.checkWait)").monospacedDigit()
                            Stepper("Seconds between tries", value: $job.checkWait, in: 0...300, step: 5).labelsHidden()
                        }
                    }
                } header: {
                    Text("Commands")
                } footer: {
                    Text("Shell commands, run in the folder in this order: Deploy, then Check — it worked if Check ends with status 0, tried again while the service comes up. If Deploy or Check fails, Rollback runs and Check is tried again. With no Check, Deploy’s own status decides; with no Rollback, a failure is only reported. No agent runs on the server and no model key leaves this Mac — ask an agent to write these commands first, then read them here.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let problem {
                    Label { Text(verbatim: problem).lineLimit(3) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                } else if working {
                    ProgressView().controlSize(.small)
                    Text("Putting it on \(job.server)…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: finish)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Schedule on the Server") {
                    working = true
                    problem = nil
                    Task {
                        problem = await jobs.schedule(job)
                        working = false
                        if problem == nil { finish() }
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready || working)
            }
            .padding(16)
        }
        .frame(width: 620, height: 720)
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, prompt: String, lines: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium))
            TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
                .lineLimit(lines)
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
        }
    }
}

extension ServerJob {
    /// A new one for tonight at 03:00 on the project's own server, if it runs on one.
    static func draft(for project: Project?, now: Date = .now) -> ServerJob {
        var at = Calendar.current.date(bySettingHour: 3, minute: 0, second: 0, of: now) ?? now
        if at <= now { at = Calendar.current.date(byAdding: .day, value: 1, to: at) ?? at }
        var server = "", login: SSHLogin?
        if case .ssh(let host, let known)? = project?.environment { server = host; login = known }
        return ServerJob(name: "", projectID: project?.id, server: server, login: login, folder: "~", runAt: at, deploy: "")
    }
}
