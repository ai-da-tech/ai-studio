import AgentKit
import AppKit
import MCPKit
import Secrets
import Store
import StudioArt
import SwiftUI

/// "Check" beside an MCP server being added or changed: starts it (or reaches it) as agents would, completes MCP's
/// handshake, lists its tools and stops it — so a wrong command, key or address shows before a task needs it. A
/// server that says who it signs in as (`…_whoami`) is asked: a token the service turns down shows here too, not
/// only when an agent first calls it (the user, 2026-12-16: "Works: 14 tools", and every call failed with 401).
/// Secrets come from the keychain in memory only, as when the project connects.
struct MCPCheckButton: View {
    /// The server as now typed; nil while it can't be checked yet.
    let config: MCPServerConfig?
    var workingDirectory: URL?
    @State private var state = CheckState.idle
    @State private var running: Task<Void, Never>?

    enum CheckState: Equatable {
        case idle, checking, works([String]), failed(String)
    }

    var body: some View {
        HStack(spacing: 8) {
            if state == .checking {
                ProgressView().controlSize(.small)
                Button("Stop") { cancel() }
            } else {
                Button("Check") { check() }
                    .disabled(config == nil)
                    .help("Start the server, list its tools and stop it, to see it is set up right")
            }
            switch state {
            case .idle:
                EmptyView()
            case .checking:
                Text("Starting the server…").font(.caption).foregroundStyle(.secondary)
            case .works(let tools):
                Label(tools.isEmpty ? String(localized: "Works, but gives no tools") : String(localized: "Works: \(tools.count) tools"),
                      systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(tools.isEmpty ? StudioColor.waiting : StudioColor.success)
                    .help(Text(verbatim: tools.joined(separator: ", ")))
            case .failed(let message):
                Label { Text(verbatim: message).lineLimit(2) } icon: { Image(systemName: "xmark.octagon.fill") }
                    .font(.caption)
                    .foregroundStyle(StudioColor.failure)
                    .help(Text(verbatim: message))
                    .textSelection(.enabled)
            }
        }
        .onChange(of: config) { cancel(); state = .idle }
        .onDisappear { cancel() }
    }

    private func cancel() {
        running?.cancel()
        running = nil
        if state == .checking { state = .idle }
    }

    private func check() {
        guard let config else { return }
        state = .checking
        let directory = workingDirectory
        running = Task {
            let outcome = await Self.check(config, workingDirectory: directory)
            guard !Task.isCancelled else { return }
            state = outcome
        }
    }

    nonisolated static func check(_ config: MCPServerConfig, workingDirectory: URL?) async -> CheckState {
        let vault = KeychainVault()
        do {
            let resolved = try await Task.detached { MCPCatalog.completingGitHub(try MCPSecrets.resolve(config, from: vault)) }.value
                .resolvingBuiltin(executable: Bundle.main.executablePath ?? "")
            let oauth = MCPOAuth(vault: vault) { url in await MainActor.run { _ = NSWorkspace.shared.open(url) } }
            let connection = MCPConnection(config: resolved, workingDirectory: workingDirectory, oauth: oauth)
            do {
                try await connection.connect(timeout: .seconds(90))
                let tools = try await connection.tools()
                if let whoami = tools.first(where: { $0.name.hasSuffix("_whoami") && ($0.inputSchema.objectValue?["required"]?.arrayValue ?? []).isEmpty }) {
                    let answer = try await connection.call(whoami.name, arguments: .object([:]))
                    if answer.isError {
                        await connection.stop()
                        return .failed(String(localized: "Starts, but: \(answer.content)"))
                    }
                }
                await connection.stop()
                return .works(tools.map(\.name))
            } catch {
                await connection.stop()
                throw error
            }
        } catch is CancellationError {
            return .idle
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
