import AgentClients
import AppKit
import Environments
import Secrets
import StudioArt
import SwiftUI
import Terminals

/// Coding agents from the ACP Registry: add one, and projects can give it tasks as `@claude`, `@codex`…
struct ExternalAgentsSection: View {
    @State private var agents = ExternalAgents.shared
    @State private var showsCatalog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Code, Codex and other coding agents").font(.title3.weight(.semibold))
                // What there is to set up and why, before the cards: each agent works in two kinds of places and
                // logs in to each separately (the user, 2026-12-11: the cards didn't say what was set up for what).
                Text("The project chooses where the agent runs. Sandbox access is separate from Mac and SSH logins. On a Mac or SSH host, agents ask before making changes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(CLIAgent.allCases) { agent in
                CLIAgentCard(agent: agent)
            }
            Divider().padding(.vertical, 8)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Other agents").font(.title3.weight(.semibold))
                    Text("Coding agents that speak the Agent Client Protocol. Each is installed on the project’s host — this Mac, an SSH host or a sandbox — when a task first goes to it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Add Agent…") { showsCatalog = true }
            }
            let added = agents.added
            if agents.addedIDs.isEmpty {
                note("None added yet. Gemini CLI, Qwen Code, goose and others are in the catalog.")
            }
            ForEach(agents.addedIDs.filter { id in !added.contains { $0.id == id } }, id: \.self) { id in
                VStack(alignment: .leading) {
                    Text(verbatim: id).font(.headline)
                    Text("Adapter unavailable. Open Add Agent to refresh the ACP catalog.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(added) { agent in
                ExternalAgentCard(agent: agent)
            }
        }
        #if DEBUG
        // `-StudioShowAgentCatalog YES` opens the catalog, for screenshots.
        .onAppear { if UserDefaults.standard.bool(forKey: "StudioShowAgentCatalog") { showsCatalog = true } }
        #endif
        .sheet(isPresented: $showsCatalog) {
            ExternalAgentCatalog { showsCatalog = false }
        }
    }
}

/// A command-line agent: its handle, and its log-in for sandboxes, kept by sbx and handed to the sandbox's
/// requests by its proxy — the key never enters a sandbox.
private struct CLIAgentCard: View {
    let agent: CLIAgent
    @State private var key = ""
    @State private var loggedIn: Bool?
    @State private var working = false
    @State private var failure: String?
    /// The Claude subscription token pasted from `claude setup-token`.
    @State private var token = ""
    @State private var awaitsToken = false
    /// Logging in with an API key instead of the account: hidden until asked for, or to switch.
    @State private var usesKey = false
    @State private var signsOut = false
    /// The sign-in running in a terminal inside AI Studio.
    @State private var signInTerminal: TerminalSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: agent.rawValue, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "@\(agent.rawValue)").font(.headline)
                    Text(verbatim: agent.name).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            placeRow(symbol: "shippingbox", title: "In Docker Sandboxes",
                     caption: agent.service == nil
                         ? (agent == .opencode
                            ? "Projects run in a Docker Sandbox. It uses the provider keys sbx keeps — Anthropic, OpenAI, OpenRouter… — set on Claude Code's or Codex's card."
                            : "Projects run in a Docker Sandbox. It logs in inside its sandbox: the first time, open a terminal in it (Sandboxes) and run kiro-cli login.")
                         : "Projects run in a Docker Sandbox. sbx keeps the login and hands it to the sandbox's requests; it never enters the sandbox.") {
                if agent.service != nil {
                    switch loggedIn {
                    case true?: Label("Logged in", systemImage: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                    case false?: Label("Not logged in", systemImage: "exclamationmark.circle").foregroundStyle(StudioColor.waiting)
                    case nil: ProgressView().controlSize(.small)
                    }
                }
            } actions: {
                if agent.service != nil, loggedIn == false, !usesKey {
                    signInButton.buttonStyle(.glassProminent)
                    if agent.service == "openai" || agent.service == "anthropic" {
                        Button("Use an API Key") { usesKey = true }
                    }
                } else if agent.service != nil, loggedIn == true, !usesKey {
                    Menu("Change") {
                        signInButton
                        Button("Use an API Key") { usesKey = true }
                        Divider()
                        Button("Sign Out", role: .destructive) { signsOut = true }
                    }
                    .fixedSize()
                    .disabled(working)
                }
            }
            if usesKey {
                HStack(spacing: 8) {
                    SecureField(text: $key, prompt: keyPrompt) { Text(verbatim: agent.service ?? "") }
                        .labelsHidden()
                        .onSubmit { Task { await save() } }
                    Button("Save Key") { Task { await save() } }.disabled(key.isEmpty || working)
                    Button("Cancel") { usesKey = false; key = "" }
                }
                .font(.callout)
                .padding(.leading, 34)
            }
            if awaitsToken, signInTerminal == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Paste the token “claude setup-token” printed. It stays with sbx and never enters a sandbox.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        SecureField(text: $token, prompt: Text(verbatim: "sk-ant-oat01-…")) { Text("Token") }
                            .onSubmit { Task { await saveToken() } }
                        Button("Save Token") { Task { await saveToken() } }.disabled(token.isEmpty || working)
                        Button("Cancel") {
                            awaitsToken = false
                            Task { await DockerSandboxes.removeClaudeLogin() }
                        }
                    }
                }
                .font(.callout)
            }
            if let failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled).lineLimit(4)
            }
            if let adapter = ExternalAgents.shared.adapter(for: agent) {
                Divider()
                placeRow(symbol: "laptopcomputer", title: "On this Mac and SSH hosts",
                         caption: "Other projects. It runs through \(adapter.name) \(adapter.version), installed where the project is when a task first goes to it, and uses its own login there.") {
                    EmptyView()
                } actions: {
                    EmptyView()
                }
                ExternalAgentDetails(agent: adapter, keyNote: loginNote)
                    .padding(.leading, 34)
            } else {
                Divider()
                placeRow(symbol: "laptopcomputer", title: "On this Mac and SSH hosts",
                         caption: "Adapter unavailable. Open Add Agent to refresh the ACP catalog.") {
                    EmptyView()
                } actions: { EmptyView() }
            }
            if agent == .claude {
                Divider()
                placeRow(symbol: "gauge.with.dots.needle.33percent", title: "Tokens",
                         caption: "A long conversation goes on in a new session, and a turn stops at its limit; where it is summed up is set for every agent on Default Model.") {
                    EmptyView()
                } actions: {
                    EmptyView()
                }
                VStack(spacing: 8) { CompactWindowRow() }
                    .font(.callout)
                    .padding(.leading, 34)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task { loggedIn = await isLoggedIn() }
        .sheet(item: $signInTerminal) { session in
            SignInTerminalSheet(session: session, service: agent.service ?? "") { found in
                // The Claude token, read off the screen as it is printed: kept by sbx, no pasting.
                Task {
                    do {
                        try await DockerSandboxes.setClaudeToken(found)
                        failure = nil
                    } catch {
                        failure = error.localizedDescription
                    }
                    await signInClosed()
                }
            } close: {
                Task { await signInClosed() }
            }
        }
        .confirmationDialog("Sign \(agent.name) out of sandboxes?", isPresented: $signsOut) {
            Button("Sign Out", role: .destructive) { Task { await signOut() } }
        } message: {
            Text("sbx forgets its login and key; sandboxes can’t reach the service until you sign in again.")
        }
    }

    /// One place the agent works: what it is, what it means for this agent, its state and what to do.
    private func placeRow(symbol: String, title: LocalizedStringKey, caption: LocalizedStringKey,
                          @ViewBuilder status: () -> some View, @ViewBuilder actions: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(StudioColor.accent).frame(width: 24).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                status().font(.caption)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions() }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { actions() }
                }.font(.callout)
                Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var loginNote: LocalizedStringKey {
        switch agent {
        case .claude: "Optional: without a key it uses your Claude login on that machine."
        case .codex: "Optional: without a key it uses your ChatGPT login on that machine."
        case .opencode, .kiro, .cursor: "Optional: without a key it logs in its own way."
        }
    }

    private var keyPrompt: Text {
        switch agent.service {
        case "openai": Text("OpenAI API key")
        case "anthropic": Text("Anthropic API key")
        default: Text("Cursor API key")
        }
    }

    private var signInButton: some View {
        Group {
            switch agent.service {
            case "openai": Button("Sign In with ChatGPT") { Task { await signIn() } }
            case "anthropic": Button("Sign In with Claude…") { Task { await startClaudeLogin() } }
            default: Button("Enter a Key…") { usesKey = true }
            }
        }
        .disabled(working)
    }

    private func save() async {
        guard !working, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        working = true
        defer { working = false }
        do {
            guard let service = agent.service else { return }
            try await DockerSandboxes.setSecret(service, key: key)
            key = ""
            usesKey = false
            failure = nil
            loggedIn = await isLoggedIn()
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Makes the login sandbox and opens Terminal with `claude setup-token` inside it.
    private func startClaudeLogin() async {
        working = true
        defer { working = false }
        do {
            try await DockerSandboxes.prepareClaudeLogin()
            let launch = try DockerSandboxes.launch(["exec", "-it", DockerSandboxes.claudeLoginSandbox, "claude", "setup-token"])
            signInTerminal = TerminalSession(name: "claude setup-token", launch: launch)
            awaitsToken = true
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func saveToken() async {
        guard !working, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        working = true
        defer { working = false }
        do {
            try await DockerSandboxes.setClaudeToken(token)
            token = ""
            awaitsToken = false
            failure = nil
            await DockerSandboxes.removeClaudeLogin()
            loggedIn = await isLoggedIn()
        } catch {
            failure = error.localizedDescription
        }
    }

    private func isLoggedIn() async -> Bool {
        guard let service = agent.service else { return true }
        if await DockerSandboxes.hasSecret(service) { return true }
        return agent == .claude ? await DockerSandboxes.hasClaudeToken() : false
    }

    /// Runs sbx's OAuth sign-in in a terminal inside AI Studio — it wants one, and opens the browser from it.
    private func signIn() async {
        guard let service = agent.service else { return }
        do {
            signInTerminal = TerminalSession(name: "sbx", launch: try DockerSandboxes.launch(["secret", "set", service, "--oauth", "--force"]))
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    /// The sign-in's terminal closed: done when sbx keeps the login now, or the token it printed was saved.
    private func signInClosed() async {
        signInTerminal?.close()
        signInTerminal = nil
        loggedIn = await isLoggedIn()
        if loggedIn == true {
            usesKey = false
            if awaitsToken {
                awaitsToken = false
                await DockerSandboxes.removeClaudeLogin()
            }
        }
    }

    private func signOut() async {
        guard let service = agent.service else { return }
        working = true
        defer { working = false }
        do {
            try await DockerSandboxes.signOut(service)
            failure = nil
            usesKey = false
            loggedIn = await isLoggedIn()
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// An added agent: its handle, and how it logs in.
private struct ExternalAgentCard: View {
    let agent: ExternalAgent

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentAvatar(agentID: ExternalAgents.handle(agent), size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "@\(ExternalAgents.handle(agent))").font(.headline)
                    Text(verbatim: "\(agent.name) \(agent.version)").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Remove", role: .destructive) { ExternalAgents.shared.remove(agent) }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Text(verbatim: agent.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            ExternalAgentDetails(agent: agent)
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// An ACP agent's API key, and a check that starts it here and shows how it logs in.
private struct ExternalAgentDetails: View {
    let agent: ExternalAgent
    /// What the key is for, under its field.
    var keyNote: LocalizedStringKey = "Optional: without a key it logs in its own way."
    @State private var key = ""
    @State private var showsKey = false
    @State private var checking = false
    @State private var status: String?
    @State private var failure: String?
    @State private var methods: [AgentAuthMethod] = []
    @State private var session: ExternalAgentSession?
    @State private var codex: CodexAppServerSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if checking {
                    ProgressView().controlSize(.small)
                    Text(verbatim: status ?? "").foregroundStyle(.secondary).lineLimit(1)
                } else if let failure {
                    Label { Text(verbatim: failure).textSelection(.enabled).lineLimit(6) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure) }
                } else if let status {
                    Label { Text(verbatim: status) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success) }
                } else {
                    Text("Not checked on this Mac yet").foregroundStyle(.secondary)
                }
                Spacer()
                if agent.apiKeyVariable != nil {
                    Button(keySaved ? "API Key Saved…" : "API Key…") { showsKey.toggle() }
                        .buttonStyle(.borderless)
                }
                Button("Check") { Task { await check() } }
                    .disabled(checking)
                    .help("Install and start it on this Mac, and see whether it is logged in")
            }
            .font(.caption)
            if showsKey, let variable = agent.apiKeyVariable {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        // Outside a Form a field shows no label of its own: the variable it fills is named before it.
                        Text(verbatim: variable).font(.code()).foregroundStyle(.secondary)
                        SecureField(text: $key, prompt: Text(keySaved ? "Saved in the keychain" : "Key")) {
                            Text(verbatim: variable)
                        }
                        .labelsHidden()
                        .onSubmit { save() }
                        Button("Save") { save() }.disabled(key.isEmpty)
                    }
                    Text(keyNote).font(.caption).foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            if !methods.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Log in:").font(.caption).foregroundStyle(.secondary)
                    ForEach(methods) { method in
                        Button(method.name) { Task { await logIn(method) } }
                            .controlSize(.small)
                            .help(Text(verbatim: method.description ?? ""))
                    }
                }
            }
        }
        .onDisappear {
            if let session { Task { await session.close() } }
            if let codex { Task { await codex.close() } }
        }
    }

    private var keySaved: Bool { KeychainSecret(account: ExternalAgents.keyAccount(agent)).isSavedForView == true }

    private func save() {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do { try ExternalAgents.shared.setAPIKey(key, for: agent) }
        catch { failure = error.localizedDescription; return }
        failure = nil
        key = ""
        showsKey = false
    }

    /// Installs and starts the agent on this Mac in the home folder, and asks how it logs in.
    private func check() async {
        checking = true
        failure = nil
        defer { checking = false }
        if let session { await session.close() }
        if let codex { await codex.close() }
        if agent.id == AgentCatalog.codex.id {
            await checkCodex()
            return
        }
        do {
            let started = try await ExternalAgents.shared.start(agent, on: LocalHost(), in: NSHomeDirectory(), progress: { status = $0 }) { _ in nil }
            session = started
            methods = await started.authMethods
            let info = await started.agentInfo ?? agent.name
            status = methods.isEmpty
                ? String(localized: "\(info) runs on this Mac.")
                : String(localized: "\(info) runs on this Mac. Log in if it asks:")
        } catch {
            failure = error.localizedDescription
            status = nil
        }
    }

    /// Codex here through its app-server: whether it is logged in, and the ways to log in when it isn't.
    private func checkCodex() async {
        do {
            let started = try await ExternalAgents.shared.startCodex(on: LocalHost(), in: NSHomeDirectory(), progress: { status = $0 }) { _ in nil }
            codex = started
            let info = await started.version.map { $0.split(separator: " ").first.map(String.init) ?? $0 } ?? agent.name
            if try await started.isLoggedIn() {
                methods = []
                status = String(localized: "\(info) runs on this Mac and is logged in.")
            } else {
                methods = [AgentAuthMethod(id: "chatgpt", name: String(localized: "ChatGPT"), description: String(localized: "Sign in with ChatGPT in Terminal"), type: "terminal", args: ["login"])]
                if ExternalAgents.shared.codexKey != nil {
                    methods.append(AgentAuthMethod(id: "apiKey", name: String(localized: "The Key Above"), description: String(localized: "Log Codex in with the OpenAI key saved here"), type: "agent", args: []))
                }
                status = String(localized: "\(info) runs on this Mac. Log in:")
            }
        } catch {
            failure = error.localizedDescription
            status = nil
        }
    }

    /// An agent's own login runs through ACP; a terminal login opens Terminal with the agent's command.
    private func logIn(_ method: AgentAuthMethod) async {
        if agent.id == AgentCatalog.codex.id {
            await logInCodex(method)
            return
        }
        if method.type == "terminal" {
            guard let command = agent.command(platform: AgentCatalog.platform(uname: "Darwin \(Self.machine)") ?? "") else { return }
            let script = FileManager.default.temporaryDirectory.appending(path: "ai-studio-login-\(agent.id).command")
            let line = AgentConfiguration.launch(command, agent: agent.id, arguments: method.args)
            try? "#!/bin/zsh -l\n\(line)\n".write(to: script, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
            return
        }
        guard let session else { return }
        do {
            try await session.authenticate(method.id)
            status = String(localized: "Logged in.")
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func logInCodex(_ method: AgentAuthMethod) async {
        do {
            if method.type == "terminal" {
                let program = try await ExternalAgents.shared.codexProgram(on: LocalHost(), in: NSHomeDirectory())
                openInTerminal(AgentConfiguration.launch(program, agent: agent.id, arguments: method.args))
                return
            }
            guard let codex, let key = ExternalAgents.shared.codexKey else { return }
            try await codex.logIn(apiKey: key)
            methods = []
            status = String(localized: "Logged in.")
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func openInTerminal(_ line: String) {
        let script = FileManager.default.temporaryDirectory.appending(path: "ai-studio-login-\(agent.id).command")
        try? "#!/bin/zsh -l\n\(line)\n".write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        NSWorkspace.shared.open(script)
    }

    private static var machine: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }
}

/// The ACP Registry's agents, to add.
private struct ExternalAgentCatalog: View {
    let done: () -> Void
    @State private var agents = ExternalAgents.shared
    @State private var search = ""

    /// In the order of `ExternalAgents.popular`; one added before and no longer there after them.
    private static let featured = ExternalAgents.popular

    private var shown: [ExternalAgent] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return agents.addable
            .filter { query.isEmpty || $0.name.lowercased().contains(query) || $0.description.lowercased().contains(query) || $0.id.contains(query) }
            .sorted { a, b in
                let ra = Self.featured.firstIndex(of: a.id) ?? Int.max
                let rb = Self.featured.firstIndex(of: b.id) ?? Int.max
                return ra != rb ? ra < rb : a.name.lowercased() < b.name.lowercased()
            }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Add an Agent", subtitle: "From the ACP Registry")
            TextField("Search", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            Divider()
            List(shown) { agent in
                HStack(alignment: .top, spacing: 10) {
                    AgentAvatar(agentID: ExternalAgents.handle(agent), size: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: agent.name).font(.body.weight(.medium))
                            Text(verbatim: agent.version).font(.caption).foregroundStyle(.tertiary)
                        }
                        Text(verbatim: agent.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        Text(verbatim: installNote(agent)).font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if agents.isAdded(agent) {
                        Button("Added") { agents.remove(agent) }.disabled(false)
                    } else {
                        Button("Add") { agents.add(agent) }
                    }
                }
                .padding(.vertical, 4)
            }
            Divider()
            HStack {
                if agents.isLoading { ProgressView().controlSize(.small) }
                if let error = agents.loadError {
                    Text("The registry can’t be reached; showing the built-in list. \(error)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("Done", action: done).buttonStyle(.glass).keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 620, height: 560)
        .task { await agents.refresh() }
    }

    private func installNote(_ agent: ExternalAgent) -> String {
        switch agent.distribution {
        case .npx(let package, _, _): "npx \(package)"
        case .uvx(let package, _, _): "uvx \(package)"
        case .binary(let platforms): String(localized: "Download for \(platforms.keys.sorted().joined(separator: ", "))")
        }
    }
}

/// A sign-in that runs in a terminal — sbx's OAuth, or `claude setup-token` in a sandbox — inside AI Studio rather
/// than in Terminal: the program opens the browser, and the sheet closes when it is done.
private struct SignInTerminalSheet: View {
    let session: TerminalSession
    let service: String
    /// A Claude token seen on the screen.
    let tokenFound: (String) -> Void
    let close: () -> Void
    @State private var reported = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(service == "anthropic" ? "Sign In with Claude" : "Sign In with ChatGPT").font(.headline)
                Text(service == "anthropic"
                     ? "Claude Code runs in a sandbox and opens the browser: sign in there, and if it asks, paste the code back here. The token it prints is kept by sbx and never enters a sandbox."
                     : "sbx opens the browser: sign in there. The login is kept by sbx and handed to sandboxes' requests by its proxy.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            TerminalPane(session: session)
                .frame(minHeight: 280)
                .background(Color(nsColor: .textBackgroundColor))
            HStack {
                if session.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the sign-in…").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Done.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(session.isRunning ? "Cancel" : "Close") { close() }
                    .keyboardShortcut(session.isRunning ? .cancelAction : .defaultAction)
            }
            .padding(16)
        }
        .frame(width: 680, height: 500)
        .task {
            // Reads the screen for the token while the program runs; the end of sbx's sign-in closes the sheet.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if service == "anthropic", !reported, let token = Self.token(in: session.screenText()) {
                    reported = true
                    tokenFound(token)
                    return
                }
                if !session.isRunning, service != "anthropic" {
                    close()
                    return
                }
            }
        }
    }

    /// A Claude Code OAuth token on the screen, whole: rows the terminal wrapped come joined.
    static func token(in screen: String) -> String? {
        guard let range = screen.range(of: #"sk-ant-oat01-[A-Za-z0-9_\-]{40,}(?=\s|$)"#, options: .regularExpression) else { return nil }
        return String(screen[range])
    }
}
