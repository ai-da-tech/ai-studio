import CodeEditing
#if !EDITOR_ONLY
import Containers
import LocalInference
#endif
import Foundation
import Observation
import StudioArt
import SwiftUI
import Updates

/// A program AI Studio takes from its project's GitHub releases rather than carrying: looked for once a day when it
/// is installed, offered in Settings, installed when the user says so — downloaded, checked against GitHub's
/// SHA-256 and kept in AI Studio's folder.
@MainActor
@Observable
final class ToolUpdates {
    /// PlantUML's native build, which draws diagrams.
    static let plantUML = ToolUpdates(tool: PlantUML.tool(), name: "PlantUML", lastCheckKey: "plantuml.lastCheck")
    #if !EDITOR_ONLY
    /// llama.cpp, which runs GGUF models on this Mac.
    static let llama = ToolUpdates(tool: LlamaInstaller.tool(), name: "llama.cpp", lastCheckKey: "llamaCpp.lastCheck",
                                   retainPrevious: true, beforeChange: { LocalEngine.llama.stop() })
    /// Lima, which runs the Docker Engine's Linux machine.
    static let lima = ToolUpdates(tool: LimaDockerEngine.tool(), name: "Lima", lastCheckKey: "lima.lastCheck")
    /// Docker CLI's compose and buildx plugins.
    static let compose = ToolUpdates(tool: DockerPlugins.compose(), name: "Docker Compose", lastCheckKey: "dockerCompose.lastCheck")
    static let buildx = ToolUpdates(tool: DockerPlugins.buildx(), name: "Docker Buildx", lastCheckKey: "dockerBuildx.lastCheck")
    /// AXe, with which agents tap, type and swipe on simulators and read their accessibility tree; the whole tree
    /// of its release, its frameworks beside it.
    static let axe = ToolUpdates(tool: ReleaseTool(repository: "cameroncooke/AXe", command: "axe", folder: "tools/axe", treeExecutable: "axe",
                                                   assetName: { tag in "AXe-macOS-\(tag)-universal.tar.gz" }),
                                 name: "AXe", lastCheckKey: "axe.lastCheck")
    #endif

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseTool.Release)
        case installing(ReleaseTool.Release)
        case failed(String)
    }

    let tool: ReleaseTool
    let name: String
    private(set) var state = State.idle
    private(set) var installed: ReleaseTool.Installed?
    private(set) var previous: ReleaseTool.Installed?
    private let retainPrevious: Bool
    private let lastCheckKey: String
    /// Done before the program is replaced or removed, such as stopping it.
    private let beforeChange: @MainActor () -> Void

    init(tool: ReleaseTool, name: String, lastCheckKey: String, retainPrevious: Bool = false, beforeChange: @escaping @MainActor () -> Void = {}) {
        self.tool = tool
        self.retainPrevious = retainPrevious
        previous = retainPrevious ? tool.previous() : nil
        self.name = name
        self.lastCheckKey = lastCheckKey
        self.beforeChange = beforeChange
        installed = tool.installed()
    }

    /// Once a day at most, and only once it is installed; quiet unless there is something newer.
    func checkInBackground() {
        guard installed != nil else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date, Date.now.timeIntervalSince(last) < 24 * 3600 { return }
        Task { await check(quietly: true) }
    }

    func check(quietly: Bool = false) async {
        if state == .checking { return }
        if case .installing = state { return }
        state = .checking
        do {
            let release = try await tool.latest()
            UserDefaults.standard.set(Date.now, forKey: lastCheckKey)
            state = tool.isNewer(release, than: installed) ? .available(release) : .upToDate
        } catch {
            state = quietly ? .idle : .failed(error.localizedDescription)
        }
    }

    func install(_ release: ReleaseTool.Release, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async {
        if case .installing = state { return }
        state = .installing(release)
        do {
            if !retainPrevious { beforeChange() }
            installed = try await tool.install(release, verifyAndKeepPrevious: retainPrevious, transport: transport)
            if retainPrevious {
                beforeChange()
                previous = tool.previous()
            }
            state = .upToDate
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Installs the latest release when nothing is installed yet: what AI Studio needs, fetched on its first run.
    func installIfMissing() async {
        guard installed == nil else { return }
        if case .installing = state { return }
        do {
            await install(try await tool.latest())
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    var busy: Bool {
        if case .installing = state { return true }
        return state == .checking
    }

    func restore(_ candidate: ReleaseTool.Installed) {
        guard !busy, previous == candidate else { return }
        do {
            try tool.restore(candidate)
            beforeChange()
            installed = candidate
            previous = nil
            state = .idle
        } catch { state = .failed(error.localizedDescription) }
    }

    func uninstall() {
        guard !busy else { return }
        previous = nil
        beforeChange()
        try? tool.uninstall()
        installed = nil
        state = .idle
    }

    var hasUpdate: Bool {
        if case .available = state, installed != nil { true } else { false }
    }
}

/// A release program's row in Settings: its version, and Install, Update or Remove.
struct ReleaseToolRow: View {
    let label: LocalizedStringKey
    let updates: ToolUpdates
    let removeTitle: LocalizedStringKey

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                if let installed = updates.installed {
                    Text(verbatim: "\(updates.name) \(installed.tag)").foregroundStyle(.secondary)
                } else {
                    Text("Not installed").foregroundStyle(.secondary)
                }
                switch updates.state {
                case .checking:
                    ProgressView().controlSize(.small)
                case .installing(let release):
                    ProgressView().controlSize(.small)
                    Text("Installing \(release.tag)…").font(.caption).foregroundStyle(.secondary)
                case .available(let release):
                    if let page = release.page { Link("What’s New", destination: page).font(.caption) }
                    Button(updates.installed == nil ? "Install \(release.tag) (\(Self.size(release)))" : "Update to \(release.tag)") {
                        Task { await updates.install(release) }
                    }
                    .buttonStyle(.glassProminent)
                case .upToDate where updates.installed != nil:
                    Label("Up to date", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(StudioColor.success)
                default:
                    Button(updates.installed == nil ? "Install…" : "Check for Updates") { Task { await updates.check() } }
                }
                if updates.installed != nil {
                    Menu {
                        Button("Check for Updates") { Task { await updates.check() } }
                        if let previous = updates.previous {
                            Button("Restore version \(previous.tag)") { updates.restore(previous) }
                        }
                        Button(removeTitle, role: .destructive) { updates.uninstall() }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .disabled(updates.busy)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Options")
                }
            }
        }
        if case .failed(let message) = updates.state {
            Text(verbatim: message).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
        }
        if updates.installed == nil, case .available = updates.state {
            Text("From \(updates.name)’s GitHub releases, checked against the SHA-256 GitHub recorded for the file; kept in AI Studio’s own folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func size(_ release: ReleaseTool.Release) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file)
    }
}
