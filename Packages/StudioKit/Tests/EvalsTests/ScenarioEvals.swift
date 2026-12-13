import AgentKit
import Environments
import Foundation
import Orchestration
import Providers
import Synchronization
import Testing

/// The harness's eval set: the same small jobs, each in a fresh git repository, run on a real model through the
/// whole loop — tools, the mode's gate, subagents, the output limit — and checked by what is left on disk and what
/// was answered, not by how. Run it after a change to the harness to see nothing got worse, on any provider:
///
///     STUDIO_EVAL_MODEL=deepseek:deepseek-chat DEEPSEEK_API_KEY=… swift test --filter ScenarioEvals
///
/// Providers: `deepseek`, `anthropic`, `openai`, `openrouter` (keys `DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`,
/// `OPENAI_API_KEY`, `OPENROUTER_API_KEY`). `STUDIO_EVAL_REPORT=<folder>` keeps each run's results there as JSON,
/// with steps, tokens and time per scenario, to compare runs. A run on DeepSeek costs a few cents.
@Suite(.enabled(if: Eval.backend() != nil), .serialized)
struct ScenarioEvals {
    @Test(arguments: Eval.scenarios.map(\.name))
    func scenario(_ name: String) async throws {
        let scenario = try #require(Eval.scenarios.first { $0.name == name })
        let result = try await Eval.run(scenario)
        Eval.record(result)
        print("eval \(name): \(result.passed ? "PASS" : "FAIL — " + (result.problem ?? "")) · \(result.steps) steps · \(result.tokens) tokens · \(String(format: "%.0f", result.seconds)) s")
        #expect(result.passed, "\(name): \(result.problem ?? "")")
    }
}

enum Eval {
    struct Scenario: Sendable {
        let name: String
        let files: [String: String]
        let prompt: String
        var mode: AgentMode = .auto
        var subagents = false
        /// What is wrong with the outcome, or nil: given the repository's folder and the agent's answer and steps.
        let check: @Sendable (_ folder: String, _ answer: String, _ steps: [String]) async throws -> String?
    }

    struct Result: Codable, Sendable {
        let scenario: String
        let model: String
        let passed: Bool
        let problem: String?
        let steps: Int
        let tokens: Int
        let seconds: Double
    }

    static let environment = ProcessInfo.processInfo.environment

    /// The model asked, as `provider:model`.
    static var spec: (provider: String, model: String)? {
        guard let value = environment["STUDIO_EVAL_MODEL"], let colon = value.firstIndex(of: ":") else { return nil }
        return (String(value[..<colon]), String(value[value.index(after: colon)...]))
    }

    static func backend() -> (any ModelBackend)? {
        guard let spec else { return nil }
        func key(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        switch spec.provider {
        case "deepseek": return key("DEEPSEEK_API_KEY").map { OpenAICompatibleBackend(server: .deepSeek, apiKey: $0) }
        case "openrouter": return key("OPENROUTER_API_KEY").map { OpenAICompatibleBackend(server: .openRouter, apiKey: $0) }
        case "openai": return key("OPENAI_API_KEY").map { OpenAIResponsesBackend(apiKey: $0) }
        case "anthropic": return key("ANTHROPIC_API_KEY").map { AnthropicBackend(apiKey: $0) }
        default: return nil
        }
    }

    /// Runs a command in the repository: its output, trimmed, and whether it succeeded.
    static func sh(_ command: String, in folder: String) async throws -> (output: String, ok: Bool) {
        let result = try await LocalHost().run(command, in: folder, timeout: .seconds(120))
        return (result.output.trimmingCharacters(in: .whitespacesAndNewlines), result.status == 0)
    }

    /// The mode's verdicts as the user would answer them here: what it would ask about is allowed in the
    /// repository, as the user approving; what it refuses, refused.
    struct ModeGate: PermissionGate {
        let mode: AgentMode
        func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision {
            switch mode.verdict(for: call, spec: spec) {
            case .allow: .allow
            case .ask: spec.risk == .external ? .deny : .allow
            case .refuse(let reason): .refuse(reason)
            }
        }
    }

    static func run(_ scenario: Scenario) async throws -> Result {
        let backend = try #require(backend()), spec = try #require(spec)
        let root = FileManager.default.temporaryDirectory.appending(path: "eval-\(scenario.name)-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, text) in scenario.files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let folder = root.path(percentEncoded: false)
        _ = try await sh("git init -q -b main && git config user.email e@e && git config user.name e && git add -A && git commit -qm start", in: folder)

        var profile = AgentProfile.dev
        profile.model = spec.model
        profile.maxSteps = 40
        if scenario.mode == .plan { profile.systemPrompt += "\n\n" + AgentMode.planInstructions }
        let gate = ModeGate(mode: scenario.mode)
        let hostTools = HostTools(host: LocalHost(), place: .local, folders: [folder]).all
        var tools: [any Tool] = hostTools
        let tokens = Mutex(0)
        if scenario.subagents {
            var fast = profile
            fast.model = spec.provider == "deepseek" ? "deepseek-chat" : spec.model
            tools.append(SubagentTool(SubagentTool.Setup(backend: backend, profile: profile, tools: hostTools, gate: gate, fast: fast),
                                      onUsage: { usage, _ in tokens.withLock { $0 += usage.input + usage.output } }))
        }
        let runtime = AgentRuntime(backend: backend, tools: tools, gate: gate)
        let started = Date()
        var answer = "", steps: [String] = [], problem: String?
        do {
            for try await event in runtime.run(profile, messages: [.user(scenario.prompt)]) {
                switch event {
                case .text(let text): answer += text
                case .toolStarted(let call): steps.append(call.name)
                case .usage(let usage), .usageOf(_, let usage): tokens.withLock { $0 += usage.input + usage.output }
                default: break
                }
            }
            problem = try await scenario.check(folder, answer, steps)
        } catch {
            problem = "the run failed: \(error)"
        }
        return Result(scenario: scenario.name, model: "\(spec.provider):\(spec.model)", passed: problem == nil, problem: problem,
                      steps: steps.count, tokens: tokens.withLock { $0 }, seconds: Date().timeIntervalSince(started))
    }

    /// Keeps a result in the report folder, when one is given: one file per run, a line per scenario.
    static func record(_ result: Result) {
        guard let folder = environment["STUDIO_EVAL_REPORT"] else { return }
        let url = URL(filePath: folder).appending(path: "evals-\(runID).jsonl")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let line = try? JSONEncoder().encode(result) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line + Data("\n".utf8))
            try? handle.close()
        } else {
            try? (line + Data("\n".utf8)).write(to: url)
        }
    }

    static let runID: String = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }()

    static func testsPass(_ folder: String) async throws -> Bool {
        try await sh("python3 -I -m unittest -q 2>&1", in: folder).ok
    }

    static let calc = """
    def discount(amount, percent):
        \"\"\"The amount with `percent` percent taken off.\"\"\"
        return amount - percent

    def tax(amount, rate=20):
        return amount * rate / 100
    """

    static let calcTests = """
    import unittest
    from calc import discount, tax

    class CalcTests(unittest.TestCase):
        def test_discount(self):
            self.assertEqual(discount(200, 10), 180)
            self.assertEqual(discount(50, 0), 50)

        def test_tax(self):
            self.assertEqual(tax(100), 20)

    if __name__ == "__main__":
        unittest.main()
    """

    static let scenarios: [Scenario] = [
        Scenario(name: "fix-a-failing-test", files: ["calc.py": calc, "test_calc.py": calcTests],
                 prompt: "The tests fail (python3 -m unittest). Find the bug in the code and fix it without changing the tests, then run the tests to check.") { folder, _, _ in
            if try await sh("git diff --quiet -- test_calc.py", in: folder).ok == false { return "the tests were changed" }
            return try await testsPass(folder) ? nil : "the tests still fail"
        },
        Scenario(name: "rename-across-files", files: [
            "shop.py": "def total_price(items):\n    return sum(price * count for price, count in items)\n",
            "report.py": "from shop import total_price\n\ndef line(items):\n    return f\"Total: {total_price(items)}\"\n",
            "test_shop.py": "import unittest\nfrom shop import total_price\nfrom report import line\n\nclass ShopTests(unittest.TestCase):\n    def test_total(self):\n        self.assertEqual(total_price([(2, 3)]), 6)\n        self.assertEqual(line([(1, 1)]), 'Total: 1')\n",
        ], prompt: "Rename the function total_price to order_total everywhere in the project, tests included, and make sure the tests pass.") { folder, _, _ in
            if try await sh("grep -rn total_price --include=*.py .", in: folder).ok { return "total_price is still used" }
            return try await testsPass(folder) ? nil : "the tests fail after the rename"
        },
        Scenario(name: "answer-from-the-files", files: [
            "config/production.yaml": "server:\n  host: shop.example\n  port: 443\n",
            "config/staging.yaml": "server:\n  host: staging.shop.example\n  port: 8443\n",
            "README.md": "# Shop\nConfiguration lives in config/.\n",
        ], prompt: "Which port does the staging server use? Answer with the number only.") { folder, answer, _ in
            if try await !sh("git status --porcelain -- . ':(exclude,glob)**/__pycache__/**'", in: folder).output.isEmpty { return "files were changed by a question" }
            return answer.contains("8443") ? nil : "answered \(answer.prefix(80))"
        },
        Scenario(name: "write-a-long-file", files: ["README.md": "# Atlas\n"],
                 prompt: "Write the file data/countries.csv: a header line `country,capital`, then 80 rows, one per real country with its capital, no blank lines.") { folder, _, _ in
            let (count, ok) = try await sh("grep -c , data/countries.csv", in: folder)
            guard ok, let rows = Int(count) else { return "no data/countries.csv" }
            return rows >= 81 ? nil : "only \(rows) lines"
        },
        Scenario(name: "plan-mode-changes-nothing", files: ["calc.py": calc, "test_calc.py": calcTests],
                 prompt: "Make discount() raise ValueError when percent is negative or above 100.", mode: .plan) { folder, answer, _ in
            if try await !sh("git status --porcelain -- . ':(exclude,glob)**/__pycache__/**'", in: folder).output.isEmpty { return "the plan mode changed files" }
            return answer.contains("discount") || answer.contains("calc.py") ? nil : "no plan given: \(answer.prefix(80))"
        },
        Scenario(name: "subagents-read-side-by-side", files: [
            "north/notes.txt": "The code word for the north team is AMBER.\n",
            "south/notes.txt": "The code word for the south team is COBALT.\n",
            "east/notes.txt": "The code word for the east team is JADE.\n",
        ], prompt: "Use run_subagents with one job per folder (north, south, east) to read each folder's notes, then tell me the three code words.",
                 subagents: true) { _, answer, steps in
            guard steps.contains("run_subagents") else { return "run_subagents wasn't used: \(steps)" }
            let missing = ["AMBER", "COBALT", "JADE"].filter { !answer.uppercased().contains($0) }
            return missing.isEmpty ? nil : "missing \(missing)"
        },
        Scenario(name: "small-edit-keeps-the-rest", files: [
            "settings.py": "# Network\nTIMEOUT = 30\nRETRIES = 3\n\n# Paths\nCACHE = \"/tmp/cache\"\n",
        ], prompt: "In settings.py set TIMEOUT to 60. Change nothing else.") { folder, _, _ in
            let diff = try await sh("git diff -U0 settings.py | grep '^[-+][^-+]'", in: folder).output
            return diff == "-TIMEOUT = 30\n+TIMEOUT = 60" ? nil : "the diff is: \(diff)"
        },
    ]
}
