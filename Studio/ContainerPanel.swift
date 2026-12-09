import Environments
import Store
import StudioArt
import SwiftUI

/// A container project's Apple container: whether Apple's container services run, whether the container exists,
/// and the actions that fit — start the services, create, start, stop or remove the container.
struct ContainerPanel: View {
    let project: Project
    @State private var system: AppleContainers.Status?
    @State private var state: ProjectContainer.State?
    @State private var busy: String?
    @State private var error: String?
    @State private var confirmsRemoval = false

    private var container: ProjectContainer { ProjectContainer(project: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(statusText).font(.callout.weight(.medium))
                Spacer()
                if let busy {
                    ProgressView().controlSize(.small)
                    Text(verbatim: busy).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                actions.disabled(busy != nil)
            }
            HStack(spacing: 14) {
                Label { Text(verbatim: container.name) } icon: { Image(systemName: "shippingbox") }
                Label { Text(verbatim: container.image.isEmpty ? "ai-studio" : container.image) } icon: { Image(systemName: "square.stack.3d.up") }
                Spacer()
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            let kits = SandboxKits.needed(in: container.hostFolders)
            if container.image.isEmpty, !kits.isEmpty {
                Label {
                    Text("Run and debug: \(kits.map(\.title).formatted(.list(type: .and)))")
                } icon: {
                    Image(systemName: "hammer")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("AI Studio's kits for the project's languages are built into its image when the container is made.")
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
        .confirmationDialog("Remove the container \(container.name)?", isPresented: $confirmsRemoval) {
            Button("Remove Container", role: .destructive) { perform(String(localized: "Removing…")) { _ in try await container.remove() } }
        } message: {
            Text("Commits not published from it are lost. The project’s folder on this Mac is not touched.")
        }
    }

    @ViewBuilder private var actions: some View {
        switch (system, state) {
        case (.stopped?, _):
            Button("Start Containers") { perform(String(localized: "Starting…")) { _ in try await AppleContainers.startSystem() } }
        case (.running?, .notCreated?):
            Button("Create Container") {
                perform(String(localized: "Creating…")) { note in try await container.create(progress: note) }
            }
            .buttonStyle(.borderedProminent)
        case (.running?, .stopped?):
            Button("Start") { perform(String(localized: "Starting…")) { _ in try await container.start() } }
            Button("Remove…", role: .destructive) { confirmsRemoval = true }
        case (.running?, .running?):
            Button("Stop") { perform(String(localized: "Stopping…")) { _ in try await container.stop() } }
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

    private var dotColor: Color {
        switch (system, state) {
        case (.running?, .running?): StudioColor.success
        case (.running?, .stopped?), (.running?, .notCreated?): Color.secondary
        case (nil, _), (.running?, nil): Color.secondary.opacity(0.5)
        default: StudioColor.waiting
        }
    }

    private var statusText: LocalizedStringKey {
        switch (system, state) {
        case (nil, _), (.running?, nil): "Checking…"
        case (.notInstalled?, _): "Apple’s container tool isn’t installed"
        case (.stopped?, _): "Apple’s container services aren’t running"
        case (.running?, .notCreated?): "The container isn’t created yet"
        case (.running?, .running?): "The container is running"
        case (.running?, .stopped?): "The container is stopped"
        case (.running?, .other(let status)?): "The container is \(status)"
        }
    }

    private func refresh() async {
        system = await AppleContainers.status()
        guard system == .running else {
            state = nil
            return
        }
        do {
            state = try await container.state()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Runs `action`, showing its steps as it reports them.
    private func perform(_ title: String, _ action: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> Void) {
        Task {
            busy = title
            error = nil
            do {
                try await action { step in Task { @MainActor in busy = step } }
            } catch {
                self.error = error.localizedDescription
            }
            busy = nil
            await refresh()
        }
    }
}
