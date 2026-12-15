import AgentKit
import Foundation
import Testing

@Suite struct SlashCommandsTests {
    let commands = [
        SlashCommand("new", summary: "A new conversation"),
        SlashCommand("model", argument: "name", summary: "Switch the model", choices: ["claude-opus-5-5", "claude-sonnet-5", "gpt-5"]),
        SlashCommand("mode", argument: "mode", summary: "Switch the mode", choices: ["manual", "accept-edits", "plan", "auto"]),
        SlashCommand("stop", summary: "Stop the agent"),
    ]

    @Test func knownNamesAreCommandsWithTheirArgument() {
        #expect(SlashCommands.parse("/new", commands: commands) == .command("new", argument: ""))
        #expect(SlashCommands.parse("/Model  claude-opus-5-5 \n", commands: commands) == .command("model", argument: "claude-opus-5-5"))
        #expect(SlashCommands.parse("/mode\nplan", commands: commands) == .command("mode", argument: "plan"))
    }

    @Test func unknownNamesAreRefusedNotSent() {
        #expect(SlashCommands.parse("/xyz", commands: commands) == .unknown("xyz"))
        #expect(SlashCommands.parse("/Frobnicate the thing", commands: commands) == .unknown("frobnicate"))
    }

    @Test func pathsAndEscapesAreSentAsText() {
        #expect(SlashCommands.parse("/usr/bin is missing", commands: commands) == .text("/usr/bin is missing"))
        #expect(SlashCommands.parse("/etc/hosts", commands: commands) == .text("/etc/hosts"))
        #expect(SlashCommands.parse("/.config", commands: commands) == .text("/.config"))
        #expect(SlashCommands.parse("/ 2 = half", commands: commands) == .text("/ 2 = half"))
        #expect(SlashCommands.parse("/1 of them", commands: commands) == .text("/1 of them"))
        #expect(SlashCommands.parse("//new is a command", commands: commands) == .text("/new is a command"))
        #expect(SlashCommands.parse(" /new", commands: commands) == .text(" /new"))
        #expect(SlashCommands.parse("hello /new", commands: commands) == .text("hello /new"))
        #expect(SlashCommands.parse("", commands: commands) == .text(""))
    }

    @Test func completionsListCommandsByPrefix() {
        #expect(SlashCommands.completions(for: "/", commands: commands).map(\.replacement) == ["/new", "/model ", "/mode ", "/stop"])
        let mo = SlashCommands.completions(for: "/mo", commands: commands)
        #expect(mo.map(\.title) == ["/model <name>", "/mode <mode>"])
        #expect(mo.allSatisfy { !$0.isComplete })
        #expect(SlashCommands.completions(for: "/st", commands: commands).first?.isComplete == true)
        #expect(SlashCommands.completions(for: "/mode", commands: commands).map(\.replacement) == ["/mode ", "/model "])
        #expect(SlashCommands.completions(for: "/zz", commands: commands).isEmpty)
        #expect(SlashCommands.completions(for: "//", commands: commands).isEmpty)
        #expect(SlashCommands.completions(for: "/usr/", commands: commands).isEmpty)
        #expect(SlashCommands.completions(for: "hi /", commands: commands).isEmpty)
    }

    @Test func completionsOfferTheArgumentsValues() {
        #expect(SlashCommands.completions(for: "/mode ", commands: commands).map(\.title) == ["manual", "accept-edits", "plan", "auto"])
        let plan = SlashCommands.completions(for: "/mode pl", commands: commands)
        #expect(plan.map(\.replacement) == ["/mode plan"])
        #expect(plan.first?.isComplete == true)
        // Prefix first, then those that only contain it.
        #expect(SlashCommands.completions(for: "/model c", commands: commands).map(\.title) == ["claude-opus-5-5", "claude-sonnet-5"])
        #expect(SlashCommands.completions(for: "/model 5", commands: commands).map(\.title) == ["claude-opus-5-5", "claude-sonnet-5", "gpt-5"])
        #expect(SlashCommands.completions(for: "/model son", commands: commands).map(\.title) == ["claude-sonnet-5"])
        #expect(SlashCommands.completions(for: "/model gpt", commands: commands).map(\.title) == ["gpt-5"])
        // Typed out whole, or past the first word: no list.
        #expect(SlashCommands.completions(for: "/mode plan", commands: commands).isEmpty)
        #expect(SlashCommands.completions(for: "/mode plan now", commands: commands).isEmpty)
        #expect(SlashCommands.completions(for: "/stop ", commands: commands).isEmpty)
    }

    @Test func pickTakesTheExactNameElseTheOnlyOneContainingIt() {
        let models = ["claude-opus-5-5", "claude-sonnet-5", "gpt-5", "GPT-5-mini"]
        func pick(_ typed: String) -> String {
            switch SlashCommands.pick(typed, among: models, names: { [$0] }) {
            case .one(let model): model
            case .ambiguous(let all): "ambiguous " + all.joined(separator: ",")
            case .none: "none"
            }
        }
        #expect(pick("GPT-5") == "gpt-5")
        #expect(pick("opus") == "claude-opus-5-5")
        #expect(pick("claude") == "ambiguous claude-opus-5-5,claude-sonnet-5")
        #expect(pick("mini") == "GPT-5-mini")
        #expect(pick("llama") == "none")
        #expect(pick("  ") == "none")
    }
}

@Suite struct ModelWindowsTests {
    @Test func manualWinsThenReportedThenGuess() {
        #expect(ModelWindows.resolve(manual: 64_000, reported: 128_000, guess: 200_000) == (64_000, .manual))
        #expect(ModelWindows.resolve(manual: nil, reported: 128_000, guess: 200_000) == (128_000, .reported))
        #expect(ModelWindows.resolve(manual: 0, reported: nil, guess: 200_000) == (200_000, .guessed))
        #expect(ModelWindows.resolve(manual: 10, reported: nil) == (nil, .unknown))
    }

    @Test func keptPerModelIDAndReusedWhateverTheCase() {
        let suite = "ModelWindowsTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let windows = ModelWindows(suite: suite)
        #expect(windows.window(for: "qwen3-coder") == nil)
        windows.set(262_144, for: " qwen3-coder ")
        #expect(windows.window(for: "qwen3-coder") == 262_144)
        #expect(windows.window(for: "Qwen3-Coder") == 262_144)
        // Another instance reads the same: set once, used everywhere.
        #expect(ModelWindows(suite: suite).all == ["qwen3-coder": 262_144])
        windows.set(131_072, for: "QWEN3-CODER")
        #expect(windows.all == ["QWEN3-CODER": 131_072])
        windows.set(5, for: "qwen3-coder")
        #expect(windows.all.isEmpty)
        windows.set(32_000, for: "llama3.1")
        windows.set(nil, for: "llama3.1")
        #expect(windows.window(for: "llama3.1") == nil)
    }

    @Test func tokensAsPeopleTypeThem() {
        #expect(ModelWindows.parse("128000") == 128_000)
        #expect(ModelWindows.parse("128 000") == 128_000)
        #expect(ModelWindows.parse("128,000") == 128_000)
        #expect(ModelWindows.parse("128K") == 128_000)
        #expect(ModelWindows.parse("1m") == 1_000_000)
        #expect(ModelWindows.parse("1.5M") == 1_500_000)
        #expect(ModelWindows.parse("1,5M") == 1_500_000)
        #expect(ModelWindows.parse("") == nil)
        #expect(ModelWindows.parse("lots") == nil)
        #expect(ModelWindows.parse("-5") == nil)
    }
}
