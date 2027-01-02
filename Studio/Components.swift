import AppKit
import Observation
import StudioArt
import SwiftUI

/// The programs AI Studio takes from their GitHub releases rather than carrying in its disk image — each downloaded,
/// checked against the SHA-256 GitHub recorded for the file and kept in AI Studio's own folder. On the first run
/// they are installed one after another, in a window that shows how far it got; the local model engine, large and
/// optional, only when asked for. App menu → Components… shows them later.
@MainActor
@Observable
final class ComponentSetup {
    static let shared = ComponentSetup()
    /// Set once the first run's setup has been through, so the window doesn't open again by itself.
    static let doneKey = "components.setUp"

    struct Component: Identifiable {
        let updates: ToolUpdates
        let purpose: LocalizedStringResource
        let isOptional: Bool
        var id: String { updates.name }
    }

    let components: [Component] = [
        Component(updates: .lima, purpose: "Runs the Docker Engine's Linux machine, for sandboxes and containers", isOptional: false),
        Component(updates: .compose, purpose: "docker compose, without Docker Desktop", isOptional: false),
        Component(updates: .buildx, purpose: "docker buildx, without Docker Desktop", isOptional: false),
        Component(updates: .plantUML, purpose: "Draws PlantUML diagrams in the editor", isOptional: false),
        Component(updates: .axe, purpose: "Lets agents tap, type and swipe on iOS simulators and read their screens’ accessibility tree", isOptional: true),
        Component(updates: .llama, purpose: "Runs open models on this Mac's GPU, privately; models are downloaded in Local Models", isOptional: true),
    ]

    private(set) var isRunning = false

    var needsFirstRun: Bool { !UserDefaults.standard.bool(forKey: Self.doneKey) }

    /// What isn't there yet among the components needed; the optional ones only when `optional` says so.
    var missing: [Component] { components.filter { $0.updates.installed == nil && !$0.isOptional } }

    var failed: [Component] {
        components.filter { if case .failed = $0.updates.state { true } else { false } }
    }

    /// Installs, one at a time, what is missing of `chosen`, then refreshes the Docker tools.
    func install(_ chosen: [Component]? = nil) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        for component in chosen ?? missing where component.updates.installed == nil {
            await component.updates.installIfMissing()
        }
        if failed.isEmpty { UserDefaults.standard.set(true, forKey: Self.doneKey) }
        await ContainerService.shared.prepare()
    }

    func install(_ component: Component) async {
        await install([component])
    }
}

/// App menu → Components…, and the window the first run opens: each program, what it is for, and where it got to.
struct ComponentsView: View {
    let setup: ComponentSetup
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI Studio’s Components").font(.title3.weight(.semibold))
                    Text("Programs AI Studio takes from their GitHub releases, each checked against the SHA-256 GitHub recorded for it and kept in AI Studio’s own folder. Nothing else on this Mac changes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Form {
                Section {
                    ForEach(setup.components.filter { !$0.isOptional }) { row($0) }
                } header: {
                    Text("Needed")
                }
                Section {
                    ForEach(setup.components.filter(\.isOptional)) { row($0) }
                } header: {
                    Text("Optional")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                InspectionTools()
                if setup.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Installing…").foregroundStyle(.secondary)
                } else if !setup.failed.isEmpty {
                    Label("Some couldn’t be installed: try again, or later from here.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioColor.failure)
                } else if setup.missing.isEmpty {
                    Label("Everything needed is installed.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(StudioColor.success)
                }
                Spacer()
                if !setup.missing.isEmpty || !setup.failed.isEmpty {
                    Button(setup.failed.isEmpty ? "Install" : "Try Again") { Task { await setup.install() } }
                        .disabled(setup.isRunning)
                }
                Button("Done") {
                    UserDefaults.standard.set(true, forKey: ComponentSetup.doneKey)
                    dismissWindow(id: "components")
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
            .font(.callout)
        }
        .padding(20)
        .frame(width: 620)
    }

    private func row(_ component: ComponentSetup.Component) -> some View {
        let updates = component.updates
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: updates.name)
                Text(component.purpose).font(.caption).foregroundStyle(.secondary)
                if case .failed(let message) = updates.state {
                    Text(verbatim: message).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
            }
            Spacer()
            switch updates.state {
            case .installing(let release):
                ProgressView().controlSize(.small)
                Text("Installing \(release.tag)…").font(.caption).foregroundStyle(.secondary)
            default:
                if let installed = updates.installed {
                    Label { Text(verbatim: installed.tag) } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                    }
                    .font(.caption)
                } else if component.isOptional || !setup.isRunning {
                    Button("Install") { Task { await setup.install(component) } }
                        .disabled(setup.isRunning)
                } else {
                    Text("Waiting").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
