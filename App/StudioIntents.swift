import AgentKit
import AppIntents
import BuiltinTools
import Foundation
import Store

/// "Ask AI Studio" for Siri, Shortcuts and Spotlight: the default agent answers with the tools that only read
/// — nothing can be approved from there, so anything that would change something is declined — and the
/// question and answer are kept as a chat to carry on in the app.
struct AskStudioIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask AI Studio"
    static let description = IntentDescription("Ask AI Studio’s agent a question. It may read but not change anything; the answer is kept as a chat.")

    @Parameter(title: "Question", requestValueDialog: "What should I ask?")
    var question: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let reply = try await QuickAsk.run(question)
        AppDelegate.current?.chats.record(question: question, reply: reply)
        if let error = reply.error { throw QuickAskFailure(error) }
        return .result(value: reply.answer, dialog: IntentDialog(stringLiteral: reply.answer))
    }
}

struct StudioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskStudioIntent(), phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"],
                    shortTitle: "Ask", systemImageName: "sparkle")
        AppShortcut(intent: RunAutomationIntent(), phrases: ["Run an automation in \(.applicationName)", "Run \(\.$automation) in \(.applicationName)"],
                    shortTitle: "Run Automation", systemImageName: "bolt")
    }
}

struct QuickAskFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One question to the default agent outside the window, without approvals.
enum QuickAsk {
    struct Reply {
        var answer = ""
        var steps: [String] = []
        var error: String?
    }

    @MainActor
    static func run(_ question: String) async throws -> Reply {
        let agent = AgentProfile.general
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        let key = try? provider.keychain.read()
        if provider.needsKey, (key ?? "").isEmpty {
            return Reply(error: String(localized: "Add an API key for \(provider.title) in AI Studio’s Settings."))
        }
        var profile = agent
        profile.model = model
        profile.systemPrompt += "\n\nYou were asked through Siri or Shortcuts: answer briefly, in plain sentences that read well aloud. You may only read; anything that would change something is declined."
        let runtime = AgentRuntime(backend: provider.backend(apiKey: key), tools: BuiltinTools.all(), gate: RiskPolicy(autoAllow: .read))
        var reply = Reply()
        do {
            for try await event in runtime.run(profile, messages: [.user(question)]) {
                switch event {
                case .toolFinished(let call, _): reply.steps.append(call.name)
                case .finished(let all): reply.answer = all.last(where: { $0.role == .assistant })?.text ?? ""
                default: break
                }
            }
        } catch {
            reply.error = error.localizedDescription
        }
        return reply
    }
}

/// An automation, as Shortcuts lists and picks them.
struct AutomationEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Automation"
    static let defaultQuery = AutomationQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct AutomationQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [AutomationEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func suggestedEntities() async throws -> [AutomationEntity] { all() }

    @MainActor
    private func all() -> [AutomationEntity] {
        (AppDelegate.current?.automations.automations ?? []).map { AutomationEntity(id: $0.id, name: $0.name) }
    }
}

/// Runs an automation now, as its trigger would: its task in the project, or its chat. Shortcuts' own
/// automations start it on a Focus, at a place or at a time.
struct RunAutomationIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Automation"
    static let description = IntentDescription("Runs one of AI Studio’s automations now: its agent gets a task in the project, or a chat.")
    static let openAppWhenRun = false

    @Parameter(title: "Automation")
    var automation: AutomationEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let automations = AppDelegate.current?.automations, let found = automations.automation(automation.id) else {
            throw QuickAskFailure(String(localized: "That automation is gone."))
        }
        await automations.runFromShortcut(found)
        return .result(dialog: IntentDialog(stringLiteral: String(localized: "Started “\(found.name)”.")))
    }
}
