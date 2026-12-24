import Store
import SwiftUI

struct ReleaseSummary: View {
    let release: GitLabRelease

    var body: some View {
        if let info = release.snapshot {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "\(release.provider == .github ? "GitHub Actions" : "GitLab") · \(info.project) · \(info.service) · \(info.environment)").bold()
                Text(verbatim: "\(info.previous) → \(release.target)").font(.headline)
                Text("Target image").font(.caption)
                Text(verbatim: info.newDigest).font(.caption.monospaced())
                Text("Automatic rollback").font(.caption)
                Text(verbatim: info.oldDigest).font(.caption.monospaced())
                Text(verbatim: "CI · \(info.commit)").font(.caption.monospaced())
            }
            .textSelection(.enabled)
        }
    }
}

struct ReleaseSheet: View {
    @State var job: ServerJob
    let jobs: ServerJobs
    let servers: [ServerEntry]
    let projects: ProjectList
    let finish: () -> Void
    @State private var checked: ServerJob?
    @State private var working = false
    @State private var problem: String?
    @State private var confirming = false

    private var ready: Bool {
        guard let release = job.release else { return false }
        return job.projectID != nil && !job.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !release.profile.isEmpty && !release.target.isEmpty && !job.server.isEmpty && job.runAt > .now
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(job.release?.provider == .github ? "GitHub release" : "GitLab release") {
                    TextField("Name", text: $job.name)
                    Picker("Project", selection: $job.projectID) {
                        Text("Choose…").tag(nil as UUID?)
                        ForEach(projects.projects) { project in
                            Text(verbatim: project.name).tag(Optional(project.id))
                        }
                    }
                    Picker("Server", selection: $job.server) {
                        Text("Choose…").tag("")
                        ForEach(servers) { server in
                            Text(verbatim: server.name).tag(server.name)
                        }
                    }
                    .onChange(of: job.server) { job.login = servers.first { $0.name == job.server }?.login }
                    if let release = Binding($job.release) {
                        TextField("Release profile", text: release.profile, prompt: Text(verbatim: "service-test"))
                        TextField("Target image tag", text: release.target, prompt: Text(verbatim: "2.4.0"))
                    }
                    DatePicker("When", selection: $job.runAt, in: Date.now...)
                }
                Section {
                    if let release = checked?.release {
                        ReleaseSummary(release: release)
                        Label("Server and images verified", systemImage: "checkmark.circle")
                            .foregroundStyle(.green)
                    }
                    Text(job.release?.provider == .github
                         ? "The server profile selects the GitHub repository, Actions workflow and GHCR package. Verification checks the protected branch and both images. Write access is confirmed only at launch."
                         : "The server profile defines the GitLab project, service, environment and health check. Verification reads the current version and both images. Only a pipeline launch confirms permission to deploy.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let problem { Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled) }
                }
            }
            .formStyle(.grouped)
            .onChange(of: job) { checked = nil; problem = nil }
            Divider()
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel, action: finish).keyboardShortcut(.cancelAction)
                Button("Verify release") {
                    working = true
                    checked = nil
                    problem = nil
                    Task {
                        defer { working = false }
                        do { checked = try await jobs.inspectRelease(job) }
                        catch { problem = error.localizedDescription }
                    }
                }
                .disabled(!ready)
                Button("Schedule release") { confirming = true }
                    .buttonStyle(.glassProminent)
                    .disabled(!ready || checked == nil)
            }.padding()
        }
        .disabled(working)
        .interactiveDismissDisabled(working)
        .frame(width: 660, height: 640)
        .alert("Schedule release with automatic rollback?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Schedule release") {
                guard let draft = checked else { return }
                working = true
                Task {
                    defer { working = false }
                    problem = await jobs.schedule(draft)
                    if problem == nil { finish() } else { checked = nil }
                }
            }
        } message: {
            if let draft = checked, let release = draft.release, let info = release.snapshot {
                Text(verbatim: "\(draft.server) · \(draft.runAt.formatted())\n\(release.provider == .github ? "GitHub Actions" : "GitLab") · \(info.project) · \(info.service) · \(info.environment)\n\(info.previous) → \(release.target)")
            }
        }
    }
}
