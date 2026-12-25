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
/// requests by its proxy — the key never enters a sandbox. Every engine gets this same card.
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
    /// Kiro logs in inside its sandbox: the sandboxes it could be signed in to, when there are several to choose from.
    @State private var kiroChoices: [String] = []
    @State private var choosesKiroSandbox = false
    /// Whether Kiro is signed in in its sandboxes: asked only when Check is pressed.
    @State private var kiroStatus: AgentPlaceStatus = .notChecked
    /// Cards fold away; the one that needs a sign-in opens by itself.
    @State private var expanded = false
    @State private var showsBalance = false
    @State private var limits: AgentLimitsModel
    @AppStorage private var macCheck: String

    init(agent: CLIAgent) {
        self.agent = agent
        _limits = State(initialValue: AgentLimitsModel(agent: agent))
        _macCheck = AppStorage(wrappedValue: "", AgentMacRow.checkKey(agent.rawValue))
    }

    private var sandboxStatus: AgentPlaceStatus {
        if agent == .kiro { return kiroStatus }
        guard agent.service != nil else {
            return .note(agent == .opencode ? String(localized: "Uses the provider keys of other agents") : String(localized: "Signs in inside its sandbox"))
        }
        switch loggedIn {
        case true?: return .signedIn
        case false?: return .signedOut
        case nil: return .checking
        }
    }

    private var summary: AgentSummary {
        var works: [String] = [], needs: [String] = []
        if agent.service != nil {
            if loggedIn == true { works.append(String(localized: "Sandbox")) } else if loggedIn == false { needs.append(String(localized: "Sandbox")) }
        }
        if macCheck == "ok" { works.append(String(localized: "Mac")) } else if macCheck == "needs" { needs.append(String(localized: "Mac")) }
        if !needs.isEmpty {
            return .text(String(localized: "Needs sign-in: \(needs.joined(separator: ", "))"), works: false)
        }
        if !works.isEmpty { return .text(String(localized: "Works: \(works.joined(separator: ", "))"), works: true) }
        return agent.service != nil && loggedIn == nil ? .text(String(localized: "Checking…"), works: false) : .none
    }

    var body: some View {
        AgentCardShell(agentID: agent.rawValue, title: "@\(agent.rawValue)", subtitle: agent.name, summary: summary, expanded: $expanded) {
            AgentBalanceButton(model: limits, shown: $showsBalance)
        } content: {
            sandboxSection
            macSection
            AgentSection {
                AgentTokensSection(agentID: agent.rawValue, exact: agent == .claude || agent == .codex)
            }
            AgentSection {
                AgentPlaceRow(symbol: "gauge.with.needle", title: "Account",
                              caption: "Plan, usage windows and when they reset. Read from this Mac’s login, only when asked.") {
                    AgentStatusView(status: .note(accountNote))
                } actions: {
                    Button("Balance…") { showsBalance = true }
                }
            }
        }
        .task {
            loggedIn = await isLoggedIn()
            if loggedIn == false || macCheck == "needs" { expanded = true }
        }
        .sheet(item: $signInTerminal) { session in
            SignInTerminalSheet(session: session, service: agent.service ?? "",
                                title: agent == .kiro ? "Sign In with Kiro" : nil,
                                message: agent == .kiro ? "kiro-cli login runs inside the sandbox and opens the browser: sign in there. Kiro keeps the login in that sandbox." : nil) { found in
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
        .confirmationDialog("Sign in to which sandbox?", isPresented: $choosesKiroSandbox) {
            ForEach(kiroChoices, id: \.self) { name in
                Button(name) { startKiroLogin(in: name) }
            }
        }
        .confirmationDialog("Sign \(agent.name) out of sandboxes?", isPresented: $signsOut) {
            Button("Sign Out", role: .destructive) { Task { await signOut() } }
        } message: {
            Text("sbx forgets its login and key; sandboxes can’t reach the service until you sign in again.")
        }
    }

    private var accountNote: String {
        if let found = limits.limits {
            return found.plan ?? String(localized: "Read \(found.fetchedAt.formatted(date: .omitted, time: .shortened))")
        }
        return String(localized: "Not read yet")
    }

    // MARK: Docker Sandbox

    private var sandboxCaption: LocalizedStringKey {
        switch agent {
        case .opencode: "It uses the provider keys sbx keeps — Anthropic, OpenAI, OpenRouter… — set on Claude Code’s or Codex’s card."
        case .kiro: "It logs in inside its sandbox: Sign In runs kiro-cli login there, in the project’s Kiro sandbox, or in one of its own when there is none."
        default: "sbx keeps the login and hands it to the sandbox’s requests; it never enters the sandbox."
        }
    }

    @ViewBuilder private var sandboxSection: some View {
        AgentPlaceRow(symbol: "shippingbox", title: "Docker Sandbox", caption: sandboxCaption) {
            AgentStatusView(status: sandboxStatus)
        } actions: {
            if agent == .kiro {
                Button("Check") { Task { await checkKiro() } }.disabled(working || kiroStatus == .checking)
                Button("Sign In") { Task { await startKiroLoginFlow() } }.buttonStyle(.glassProminent).disabled(working)
            }
            if agent.service != nil, !usesKey {
                if loggedIn == false {
                    Button("Sign In") { signInAction() }.buttonStyle(.glassProminent).disabled(working)
                    Button("Use API Key…") { usesKey = true }
                } else if loggedIn == true {
                    Menu("Manage") {
                        if agent.service != "cursor" { Button("Sign In Again") { signInAction() } }
                        Button("Use API Key…") { usesKey = true }
                        Divider()
                        Button("Sign Out", role: .destructive) { signsOut = true }
                    }
                    .fixedSize()
                    .disabled(working)
                }
            }
        }
        if usesKey, agent.service != nil {
            AgentKeyField(prompt: "\(agent.name) API key", destination: "Kept by sbx on this Mac; it never enters the sandbox.",
                          key: $key, disabled: working, save: { Task { await save() } }, cancel: { usesKey = false; key = "" })
        }
        if awaitsToken, signInTerminal == nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("Paste the token “claude setup-token” printed. It stays with sbx and never enters a sandbox.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    SecureField(text: $token, prompt: Text(verbatim: "sk-ant-oat01-…")) { Text("Token") }
                        .labelsHidden()
                        .onSubmit { Task { await saveToken() } }
                    Button("Save") { Task { await saveToken() } }.disabled(token.isEmpty || working)
                    Button("Cancel") {
                        awaitsToken = false
                        Task { await DockerSandboxes.removeClaudeLogin() }
                    }
                }
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.leading, AgentRowMetrics.inset)
        }
        AgentFailureLine(text: failure)
    }

    // MARK: This Mac

    @ViewBuilder private var macSection: some View {
        AgentSection {
            if let adapter = ExternalAgents.shared.adapter(for: agent) {
                AgentMacRow(agent: adapter, checkID: agent.rawValue, title: "This Mac and SSH",
                            caption: "Other projects. It runs through \(adapter.name) \(adapter.version), installed where the project is when a task first goes to it, and uses its own login there.")
            } else {
                AgentPlaceRow(symbol: "laptopcomputer", title: "This Mac and SSH",
                              caption: "Open Add Agent to refresh the ACP catalog.") {
                    AgentStatusView(status: .note(String(localized: "Adapter unavailable")))
                } actions: {
                    EmptyView()
                }
            }
        }
    }

    private func signInAction() {
        switch agent.service {
        case "openai": Task { await signIn() }
        case "anthropic": Task { await startClaudeLogin() }
        default: usesKey = true
        }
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

    /// Finds the sandboxes Kiro lives in (making one when there is none) and signs in to the one, or the chosen one.
    private func startKiroLoginFlow() async {
        working = true
        defer { working = false }
        do {
            let names = try await DockerSandboxes.sandboxesForLogin(kit: agent.kit)
            failure = nil
            if names.count == 1 {
                startKiroLogin(in: names[0])
            } else {
                kiroChoices = names
                choosesKiroSandbox = true
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Asks Kiro's sandboxes whether it is signed in, when the user presses Check.
    private func checkKiro() async {
        kiroStatus = .checking
        do {
            switch try await DockerSandboxes.kiroSignedIn(kit: agent.kit) {
            case true?: kiroStatus = .signedIn
            case false?: kiroStatus = .signedOut
            case nil: kiroStatus = .note(String(localized: "No sandbox to check"))
            }
        } catch {
            kiroStatus = .failed(error.localizedDescription)
        }
    }

    private func startKiroLogin(in sandbox: String) {
        do {
            let launch = try DockerSandboxes.launch(["exec", "-it", sandbox, "kiro-cli", "login"])
            signInTerminal = TerminalSession(name: "kiro-cli login", launch: launch)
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
        if agent == .kiro { await checkKiro() }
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
    @State private var expanded = false
    @AppStorage private var macCheck: String

    init(agent: ExternalAgent) {
        self.agent = agent
        _macCheck = AppStorage(wrappedValue: "", AgentMacRow.checkKey(agent.id))
    }

    var body: some View {
        AgentCardShell(agentID: ExternalAgents.handle(agent), title: "@\(ExternalAgents.handle(agent))", subtitle: "\(agent.name) \(agent.version)",
                       summary: macCheck == "ok" ? .text(String(localized: "Works: Mac"), works: true)
                           : macCheck == "needs" ? .text(String(localized: "Needs sign-in: Mac"), works: false) : .none,
                       expanded: $expanded) {
            Menu {
                Button("Remove", role: .destructive) { ExternalAgents.shared.remove(agent) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } content: {
            Text(verbatim: agent.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            AgentSection {
                AgentMacRow(agent: agent, checkID: agent.id, title: "This Mac", caption: nil)
            }
        }
    }
}

/// The login on this Mac and SSH hosts, in the rows and words of the sandbox's: an API key, a check that starts the
/// agent here, and the ways it offers to log in. The result of the last check is kept, so a card doesn't start unchecked.
private struct AgentMacRow: View {
    let agent: ExternalAgent
    /// What the last check's result is kept under.
    let checkID: String
    let title: LocalizedStringKey
    let caption: LocalizedStringKey?
    @State private var key = ""
    @State private var showsKey = false
    @State private var checking = false
    @State private var progress: String?
    @State private var failure: String?
    @State private var methods: [AgentAuthMethod] = []
    @State private var session: ExternalAgentSession?
    @State private var codex: CodexAppServerSession?
    /// A login that runs in a terminal inside AI Studio.
    @State private var loginTerminal: TerminalSession?
    @AppStorage private var stored: String

    static func checkKey(_ id: String) -> String { "agentMacCheck.\(id)" }

    init(agent: ExternalAgent, checkID: String, title: LocalizedStringKey, caption: LocalizedStringKey?) {
        self.agent = agent
        self.checkID = checkID
        self.title = title
        self.caption = caption
        _stored = AppStorage(wrappedValue: "", Self.checkKey(checkID))
    }

    private var status: AgentPlaceStatus {
        if checking { return .checking }
        if let failure { return .failed(failure) }
        switch stored {
        case "ok": return .signedIn
        case "needs": return .signedOut
        default: return .notChecked
        }
    }

    /// Where an engine offers a login before a check has listed its methods.
    private var signInMethods: [AgentAuthMethod] {
        if !methods.isEmpty { return methods }
        if agent.id == AgentCatalog.codex.id {
            return [AgentAuthMethod(id: "chatgpt", name: String(localized: "ChatGPT"), description: String(localized: "Sign in with ChatGPT in Terminal"), type: "terminal", args: ["login"])]
        }
        if checkID == CLIAgent.kiro.rawValue {
            return [AgentAuthMethod(id: "kiro-login", name: "Kiro", description: String(localized: "Sign in with kiro-cli login in Terminal"), type: "terminal", args: ["login"])]
        }
        return []
    }

    private var keyAvailable: Bool { agent.apiKeyVariable != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AgentPlaceRow(symbol: "laptopcomputer", title: title, caption: caption) {
                AgentStatusView(status: status)
            } actions: {
                actions
            }
            if checking, let progress {
                Text(verbatim: progress).font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.leading, AgentRowMetrics.inset)
            }
            if showsKey, keyAvailable {
                AgentKeyField(prompt: "\(agent.name) API key",
                              destination: keySaved ? "Stored in the Keychain; a key is saved. Without one it uses its own login on that machine."
                                  : "Stored in the Keychain. Optional: without one it uses its own login on that machine.",
                              key: $key, save: save, cancel: { showsKey = false; key = "" })
            }
            AgentFailureLine(text: failure)
        }
        .sheet(item: $loginTerminal) { terminal in
            SignInTerminalSheet(session: terminal, service: "", title: "Sign In with \(agent.name)",
                                message: "The agent’s own login runs here and opens the browser: sign in there. The sheet closes when it is done.",
                                tokenFound: { _ in }, close: { closeLogin() })
        }
        .onDisappear {
            if let session { Task { await session.close() } }
            if let codex { Task { await codex.close() } }
        }
    }

    @ViewBuilder private var actions: some View {
        if checking {
            EmptyView()
        } else if stored == "ok" {
            Menu("Manage") {
                Button("Check Again") { Task { await check() } }
                if !signInMethods.isEmpty {
                    Menu("Sign In Again") { ForEach(signInMethods) { method in Button(method.name) { Task { await logIn(method) } } } }
                }
                Button("Use API Key…") { showsKey = true }.disabled(!keyAvailable)
            }
            .fixedSize()
        } else if stored == "needs" {
            signInControl
            Button("Use API Key…") { showsKey = true }
                .disabled(!keyAvailable)
                .help(keyAvailable ? "" : "This agent takes no API key.")
        } else {
            Button("Check") { Task { await check() } }
                .help("Install and start it on this Mac, and see whether it is signed in")
            Button("Use API Key…") { showsKey = true }
                .disabled(!keyAvailable)
                .help(keyAvailable ? "" : "This agent takes no API key.")
        }
    }

    @ViewBuilder private var signInControl: some View {
        let list = signInMethods
        if list.count > 1 {
            Menu("Sign In") { ForEach(list) { method in Button(method.name) { Task { await logIn(method) } } } }
                .fixedSize()
        } else if let only = list.first {
            Button("Sign In") { Task { await logIn(only) } }.buttonStyle(.glassProminent)
        } else {
            Button("Check") { Task { await check() } }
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
            let started = try await ExternalAgents.shared.start(agent, on: LocalHost(), in: NSHomeDirectory(), progress: { progress = $0 }) { _ in nil }
            session = started
            methods = await started.authMethods
            stored = methods.isEmpty ? "ok" : "needs"
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Codex here through its app-server: whether it is logged in, and the ways to log in when it isn't.
    private func checkCodex() async {
        do {
            let started = try await ExternalAgents.shared.startCodex(on: LocalHost(), in: NSHomeDirectory(), progress: { progress = $0 }) { _ in nil }
            codex = started
            if try await started.isLoggedIn() {
                methods = []
                stored = "ok"
            } else {
                methods = []
                stored = "needs"
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    /// An agent's own login runs through ACP; a terminal login opens Terminal with the agent's command.
    private func logIn(_ method: AgentAuthMethod) async {
        if agent.id == AgentCatalog.codex.id {
            await logInCodex(method)
            return
        }
        if method.type == "terminal" {
            if method.id == "kiro-login" {
                openLogin(line: AgentConfiguration.launch("kiro-cli", agent: "kiro", arguments: method.args))
                return
            }
            guard let command = agent.command(platform: AgentCatalog.platform(uname: "Darwin \(Self.machine)") ?? "") else { return }
            openLogin(line: AgentConfiguration.launch(command, agent: agent.id, arguments: method.args))
            return
        }
        guard let session else {
            await check()
            return
        }
        do {
            try await session.authenticate(method.id)
            stored = "ok"
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    /// A login that runs in a terminal inside AI Studio: the agent's command, through the login shell.
    private func openLogin(line: String) {
        loginTerminal = TerminalSession(name: "\(agent.name) login",
                                        launch: ProcessLaunch(executable: "/bin/zsh", arguments: ["-l", "-c", line], environment: [:]))
    }

    private func closeLogin() {
        loginTerminal?.close()
        loginTerminal = nil
        Task { await check() }
    }

    private func logInCodex(_ method: AgentAuthMethod) async {
        do {
            let program = try await ExternalAgents.shared.codexProgram(on: LocalHost(), in: NSHomeDirectory())
            openLogin(line: AgentConfiguration.launch(program, agent: agent.id, arguments: method.args))
        } catch {
            failure = error.localizedDescription
        }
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
    var title: LocalizedStringKey?
    var message: LocalizedStringKey?
    /// A Claude token seen on the screen.
    let tokenFound: (String) -> Void
    let close: () -> Void
    @State private var reported = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if let title {
                    Text(title).font(.headline)
                } else {
                    Text(service == "anthropic" ? "Sign In with Claude" : "Sign In with ChatGPT").font(.headline)
                }
                Text(message ?? (service == "anthropic"
                     ? "Claude Code runs in a sandbox and opens the browser: sign in there, and if it asks, paste the code back here. The token it prints is kept by sbx and never enters a sandbox."
                     : "sbx opens the browser: sign in there. The login is kept by sbx and handed to sandboxes' requests by its proxy."))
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
