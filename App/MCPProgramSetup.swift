import Secrets
import Store
import StudioArt
import SwiftUI
import TaskSources

/// Whether one of the MCP programs (atlassian-mcp, k8s-mcp) is on this Mac, and installing it with one click.
@MainActor @Observable
final class MCPProgramSetup {
    static let atlassian = MCPProgramSetup(.atlassian)
    static let kubernetes = MCPProgramSetup(.kubernetes)

    let program: MCPProgram
    private(set) var installed: URL?

    private init(_ program: MCPProgram) {
        self.program = program
        installed = program.installed()
    }

    private(set) var step: String?
    private(set) var errorMessage: String?

    func install() {
        guard step == nil else { return }
        errorMessage = nil
        step = String(localized: "Looking for a release…")
        Task {
            do {
                installed = try await MCPProgramInstaller.install(program, progress: { step in
                    await MainActor.run {
                        self.step = switch step {
                        case .downloading: String(localized: "Downloading…")
                        case .building: String(localized: "Building from source; this takes a few minutes…")
                        }
                    }
                })
            } catch {
                errorMessage = error.localizedDescription
            }
            step = nil
        }
    }
}

/// Sharing the Jira account between the Atlassian MCP server and the Jira task source.
enum AtlassianSetup {
    /// The Jira token of a project's Atlassian MCP server for this site and account, if it has one.
    static func jiraToken(in servers: [MCPServerConfig], site: String, email: String) -> String? {
        let host = URL(string: site.hasPrefix("http") ? site : "https://" + site)?.host()
        for server in servers {
            guard case .stdio(_, _, let env) = server.transport, let url = env["JIRA_URL"], let token = env["JIRA_API_TOKEN"], !token.isEmpty,
                  URL(string: url)?.host() == host, env["JIRA_USERNAME"]?.caseInsensitiveCompare(email) == .orderedSame else { continue }
            if !MCPSecrets.isReference(token) { return token }
            if case .stdio(_, _, let resolved)? = (try? MCPSecrets.resolve(server, from: KeychainVault()))?.transport { return resolved["JIRA_API_TOKEN"] }
        }
        return nil
    }

    /// What the Atlassian preset can start with, from a Jira task source whose token is saved.
    static func presetValues(from sources: [TaskSourceConfig]) -> [String: String] {
        for source in sources {
            guard case .jira(let site, let email, _) = source.kind, !site.isEmpty, !email.isEmpty,
                  let token = (try? KeychainSecret(account: TaskSourceSync.jiraTokenAccount(site: site, email: email)).read()) ?? nil, !token.isEmpty else { continue }
            return ["JIRA_URL": site, "JIRA_USERNAME": email, "JIRA_API_TOKEN": token]
        }
        return [:]
    }
}

/// An MCP program's state: where it is, or a button that installs it.
struct MCPProgramStatus: View {
    let setup: MCPProgramSetup
    /// What it is used for here, after "Installed".
    let purpose: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let installed = setup.installed {
                Label {
                    Text("\(Text(verbatim: setup.program.command)) is installed — \(Text(purpose))")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                }
                .help(Text(verbatim: installed.path(percentEncoded: false)))
            } else {
                HStack {
                    Label("\(Text(verbatim: setup.program.command)) isn’t installed", systemImage: "shippingbox")
                        .foregroundStyle(StudioColor.waiting)
                    Spacer()
                    if let step = setup.step {
                        ProgressView().controlSize(.small)
                        Text(verbatim: step).foregroundStyle(.secondary)
                    } else {
                        Button("Install") { setup.install() }
                            .help("Downloads its release for this Mac, or builds it from source with Rust")
                    }
                }
            }
            if let error = setup.errorMessage {
                Text(verbatim: error)
                    .foregroundStyle(StudioColor.failure)
                    .textSelection(.enabled)
                    .lineLimit(6)
            }
        }
        .font(.caption)
    }
}
