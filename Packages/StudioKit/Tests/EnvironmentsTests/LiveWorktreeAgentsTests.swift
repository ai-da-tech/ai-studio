import AgentKit
import Foundation
import Providers
import Testing
@testable import Environments

/// Two agents on a real model, at the same time, each on its task's own working copy: what each changes and commits
/// stays on its branch, and the main copy is left as it was. Runs only with `DEEPSEEK_API_KEY`; costs a cent or two.
@Suite(.enabled(if: !(ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"] ?? "").isEmpty))
struct LiveWorktreeAgentsTests {
    struct Allow: PermissionGate { func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision { .allow } }

    @Test func twoAgentsWorkSideBySideInTheirOwnCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "live-worktrees-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.path(percentEncoded: false), host = LocalHost()
        func sh(_ command: String, _ place: String? = nil) async throws -> String {
            try await host.run(command, in: place ?? folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q -b main && git config user.email t@t && git config user.name t && printf 'Hello, world\\n' > greeting.txt && git add -A && git commit -qm init")
        // Something of the user's, not committed: neither agent sees or touches it.
        _ = try await sh("printf 'draft\\n' > mine.txt")

        let backend = OpenAICompatibleBackend(server: .deepSeek, apiKey: ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"])
        let jobs = [
            ("ai/one", "In greeting.txt replace the word Hello with Hi. Then commit it with git (git commit -am 'Greet shorter'). Say done."),
            ("ai/two", "Create a file notes.md with the single line: Two was here. Then add and commit it with git (git add notes.md && git commit -m 'Add notes'). Say done."),
        ]
        let copies = try await withThrowingTaskGroup(of: (String, String, [String]).self) { group in
            for (branch, job) in jobs {
                group.addTask {
                    let copy = try await TaskWorktrees.make(of: folder, task: UUID(), branch: branch, on: host)
                    var profile = AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "You work in a git repository with the tools given. Be brief.", model: "deepseek-chat")
                    profile.maxSteps = 12
                    profile.maxTokens = AgentLimits.defaultTokens
                    let runtime = AgentRuntime(backend: backend, tools: HostTools(host: host, place: .local, folders: [copy]).all, gate: Allow())
                    var steps: [String] = []
                    for try await event in runtime.run(profile, messages: [.user(job)]) {
                        if case .toolStarted(let call) = event { steps.append(call.name) }
                    }
                    return (branch, copy, steps)
                }
            }
            var all: [(String, String, [String])] = []
            for try await result in group { all.append(result) }
            return all
        }
        for (branch, copy, steps) in copies { print("\(branch) in \(copy.split(separator: "/").suffix(3).joined(separator: "/")): \(steps)") }

        #expect(try await sh("git log --format=%s -1 ai/one") == "Greet shorter")
        #expect(try await sh("git show ai/one:greeting.txt") == "Hi, world")
        #expect(try await sh("git log --format=%s -1 ai/two") == "Add notes")
        // The model's words may differ a little (a full stop); the line is what counts.
        let notes = try await sh("git show ai/two:notes.md 2>&1")
        print("notes.md on ai/two: \(notes)")
        #expect(notes.localizedCaseInsensitiveContains("Two was here"))
        // Each branch has only its own change; the main copy has neither, and the user's file is as it was.
        #expect(try await sh("git show ai/one:notes.md 2>/dev/null; true") == "")
        #expect(try await sh("git show ai/two:greeting.txt") == "Hello, world")
        #expect(try await sh("cat greeting.txt") == "Hello, world")
        #expect(try await sh("cat mine.txt") == "draft")
        #expect(try await sh("git branch --show-current") == "main")
        for (branch, copy, _) in copies {
            #expect(await TaskWorktrees.remove(copy, of: folder, branch: branch, on: host), "a committed copy is removed")
        }
    }
}
