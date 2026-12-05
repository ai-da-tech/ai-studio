import Environments
import Store
import StudioArt
import SwiftUI

/// A sandbox project's Docker Sandbox: whether sbx and its daemon run, whether the sandbox exists,
/// and the actions that fit — start the daemon, create, start, stop or remove the sandbox.
struct SandboxPanel: View {
    let project: Project
    /// Blocked requests waiting for an answer.
    var waiting = 0
    var openNetwork: () -> Void = {}
    @State private var daemon: DockerSandboxes.Status?
    @State private var state: ProjectSandbox.State?
    @State private var busy: String?
    @State private var error: String?
    @State private var confirmsRemoval = false

    private var sandbox: ProjectSandbox { ProjectSandbox(project: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                statusDot
                Text(statusText)
                    .font(.callout.weight(.medium))
                Spacer()
                if let busy {
                    ProgressView().controlSize(.small)
                    Text(verbatim: busy).font(.caption).foregroundStyle(.secondary)
                }
                actions
                    .disabled(busy != nil)
            }
            HStack(spacing: 14) {
                Label { Text(verbatim: sandbox.name) } icon: { Image(systemName: "checkerboard.shield") }
                Label { Text(verbatim: sandbox.kit) } icon: { Image(systemName: "puzzlepiece.extension") }
                Spacer()
                Button(action: openNetwork) {
                    Label {
                        Text(waiting > 0 ? "Network · \(waiting) waiting" : "Network")
                    } icon: {
                        Image(systemName: waiting > 0 ? "network.badge.shield.half.filled" : "network")
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(waiting > 0 ? StudioColor.waiting : StudioColor.accent)
                .help("What the sandbox may reach, and what it tried")
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            let kits = SandboxKits.needed(in: sandbox.hostFolders)
            if !kits.isEmpty {
                Label {
                    Text("Run and debug: \(kits.map(\.title).formatted(.list(type: .and)))")
                } icon: {
                    Image(systemName: "hammer")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("AI Studio's kits for the project's languages go into the sandbox when it is made. A sandbox made before has none of them: remove it and create it again.")
            }
            if let error {
                Text(verbatim: error)
                    .font(.caption.monospaced())
                    .foregroundStyle(StudioColor.failure)
                    .lineLimit(6)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: project) { await refresh() }
        .confirmationDialog("Remove the sandbox \(sandbox.name)?", isPresented: $confirmsRemoval) {
            Button("Remove Sandbox", role: .destructive) { perform(String(localized: "Removing…")) { try await sandbox.remove() } }
        } message: {
            Text("Commits not fetched from its git remote are lost. The project’s folder on this Mac is not touched.")
        }
    }

    @ViewBuilder private var actions: some View {
        switch (daemon, state) {
        case (.stopped?, _):
            Button("Start sandboxd") { perform(String(localized: "Starting…")) { try await DockerSandboxes.startDaemon() } }
        case (.running?, .notCreated?):
            Button("Create Sandbox") {
                perform(String(localized: "Creating…")) { try await sandbox.create() }
            }
            .buttonStyle(.borderedProminent)
        case (.running?, .stopped?):
            Button("Start") { perform(String(localized: "Starting…")) { try await sandbox.start() } }
            Button("Remove…", role: .destructive) { confirmsRemoval = true }
        case (.running?, .running?):
            Button("Stop") { perform(String(localized: "Stopping…")) { try await sandbox.stop() } }
            Button("Remove…", role: .destructive) { confirmsRemoval = true }
        case (.running?, .other?):
            Button("Remove…", role: .destructive) { confirmsRemoval = true }
        default:
            EmptyView()
        }
        Button {
            Task { await refresh() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .help("Check again")
        .accessibilityLabel("Check again")
    }

    private var statusDot: some View {
        Circle()
            .fill(dotColor)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }

    private var dotColor: Color {
        switch (daemon, state) {
        case (.running?, .running?): StudioColor.success
        case (.running?, .stopped?), (.running?, .notCreated?): Color.secondary
        case (nil, _), (.running?, nil): Color.secondary.opacity(0.5)
        default: StudioColor.waiting
        }
    }

    private var statusText: LocalizedStringKey {
        switch (daemon, state) {
        case (nil, _), (.running?, nil): "Checking…"
        case (.notInstalled?, _): "Docker Sandboxes (sbx) isn’t installed"
        case (.stopped?, _): "The sandboxd daemon isn’t running"
        case (.running?, .notCreated?): "The sandbox isn’t created yet"
        case (.running?, .running?): "The sandbox is running"
        case (.running?, .stopped?): "The sandbox is stopped"
        case (.running?, .other(let status)?): "The sandbox is \(status)"
        }
    }

    private func refresh() async {
        daemon = await DockerSandboxes.status()
        guard daemon == .running else {
            state = nil
            return
        }
        do {
            state = try await sandbox.state()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func perform(_ title: String, _ action: @escaping @Sendable () async throws -> Void) {
        Task {
            busy = title
            error = nil
            do {
                try await action()
            } catch {
                self.error = error.localizedDescription
            }
            busy = nil
            await refresh()
        }
    }
}
