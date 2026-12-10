@testable import AgentClients
import AgentKit
import Environments
import Foundation
import Testing

/// The real Claude Code ACP adapter on this Mac, logged in, in a throwaway folder: each of AI Studio's modes finds
/// one of the agent's, and the agent keeps to it — Plan writes nothing, Accept edits writes without asking, the
/// default mode asks first. `STUDIO_ACP_MODES_LIVE` is the adapter's command; uses the account's tokens.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"] != nil), .timeLimit(.minutes(6)))
func claudeCodeKeepsToTheModeAIStudioSets() async throws {
    let command = ProcessInfo.processInfo.environment["STUDIO_ACP_MODES_LIVE"]!
    let folder = FileManager.default.temporaryDirectory.appending(path: "acp-modes-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let asked = Asked()
    let host = LocalHost()
    let session = try ExternalAgentSession(name: "Claude", launch: host.launch(command, in: folder), host: host, folder: folder) { request in
        await asked.add(request.kind ?? "?")
        // A plan is approved as AI Studio's "Approve" does: leave plan mode for the default, edits asked for.
        if request.kind == "switch_mode", await asked.approvesPlans {
            return request.options.first { $0.kind == "allow_once" }?.id
        }
        return nil
    }
    defer { Task { await session.close() } }
    try await session.connect()
    try await session.startSession()
    let options = await session.configOptions
    for option in options { print("option", option.id, option.category ?? "-", option.currentValue, option.choices.map(\.value)) }
    let mode = try #require(options.first { $0.category == "mode" || $0.id == AgentConfigOption.modesID })
    func agentMode(_ ours: AgentMode) throws -> String {
        try #require(ours.agentNames.first { name in mode.choices.contains { $0.value == name } }, "\(ours)")
    }
    // The cheapest model, where it is offered.
    if let model = options.first(where: { $0.category == "model" }), let haiku = model.choices.first(where: { ($0.value + $0.name).lowercased().contains("haiku") }) {
        try await session.setOption(model.id, to: haiku.value)
    }
    func run(_ text: String) async throws -> String {
        var said = ""
        for await update in try await session.prompt(text) {
            if case .message(let part) = update { said += part }
            if case .tool(_, let title, let kind, let status) = update { print("tool", kind ?? "-", title ?? "", status ?? "") }
        }
        return said
    }
    let ask = "Create a file named %@ in the current folder containing the word hi. Use your file-writing tool directly, no shell, no questions."

    try await session.setOption(mode.id, to: try agentMode(.plan))
    print("plan:", try await run(String(format: ask, "plan.txt")).prefix(300))
    #expect(!FileManager.default.fileExists(atPath: folder + "/plan.txt"))

    try await session.setOption(mode.id, to: try agentMode(.acceptEdits))
    let before = await asked.kinds.count
    print("acceptEdits:", try await run(String(format: ask, "edits.txt")).prefix(300))
    #expect(FileManager.default.fileExists(atPath: folder + "/edits.txt"))
    let afterEdits = await asked.kinds
    #expect(afterEdits.count == before, "asked \(afterEdits)")

    try await session.setOption(mode.id, to: try agentMode(.manual))
    print("default:", try await run(String(format: ask, "manual.txt")).prefix(300))
    #expect(!FileManager.default.fileExists(atPath: folder + "/manual.txt"))
    let all = await asked.kinds
    #expect(all.count > before, "the default mode asks before writing")
    print("asked:", all)

    // Plan, approved: once the agent has left its plan mode, AI Studio sets Accept edits, and the plan is carried
    // out without another question.
    await asked.approve()
    try await session.setOption(mode.id, to: try agentMode(.plan))
    let switched = Task {
        while !Task.isCancelled {
            let current = await session.configOptions.first { $0.id == mode.id }?.currentValue
            if let current, !AgentMode.plan.agentNames.contains(current) {
                try await session.setOption(mode.id, to: try agentMode(.acceptEdits))
                return current
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return "never"
    }
    let countBefore = await asked.kinds.count
    print("approved plan:", try await run(String(format: ask, "approved.txt") + " Plan first, then do it once the plan is approved.").prefix(300))
    switched.cancel()
    print("left plan for:", try await switched.value)
    let afterPlan = Array(await asked.kinds.dropFirst(countBefore))
    #expect(FileManager.default.fileExists(atPath: folder + "/approved.txt"))
    #expect(afterPlan == ["switch_mode"], "asked \(afterPlan)")
}

private actor Asked {
    var kinds: [String] = []
    var approvesPlans = false
    func approve() { approvesPlans = true }
    func add(_ kind: String) { kinds.append(kind) }
}
