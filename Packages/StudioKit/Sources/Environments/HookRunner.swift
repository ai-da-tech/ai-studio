import AgentKit
import BuiltinTools
import Foundation
import Store

/// A project's hooks, run on its host in its main folder.
public struct HookRunner: ToolHooks {
    let hooks: [ToolHook]
    let host: any ProjectHost
    let folder: String
    static let timeout = Duration.seconds(120)
    /// The most of a hook's output that reaches the agent.
    static let outputLimit = 8_000

    public init?(hooks: [ToolHook], host: any ProjectHost, folder: String) {
        guard hooks.contains(where: \.isEnabled) else { return nil }
        self.hooks = hooks
        self.host = host
        self.folder = folder
    }

    /// The call as the hook reads it on its input.
    static func input(_ event: ToolHook.Event, _ call: ToolCall, result: ToolResult? = nil) -> String {
        var object: [String: JSONValue] = ["event": .string(event.rawValue), "tool": .string(call.name), "input": call.arguments]
        if let result { object["result"] = .object(["content": .string(result.content), "isError": .bool(result.isError)]) }
        return String(decoding: JSONValue.object(object).json(), as: UTF8.self)
    }

    /// Runs `hook` with `input`: its status and output.
    func run(_ hook: ToolHook, input: String) async -> (status: Int32, output: String) {
        let file = "/tmp/ai-studio-hook-\(UUID().uuidString).json"
        do {
            try await host.write(Data(input.utf8), to: file)
            let script = "(" + hook.command + ") < " + Shell.quote(file) + "; status=$?; rm -f " + Shell.quote(file) + "; exit $status"
            let result = try await host.run("sh -c " + Shell.quote(script), in: folder, timeout: Self.timeout)
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return (result.timedOut ? 124 : result.status, String(output.suffix(Self.outputLimit)))
        } catch {
            return (1, error.localizedDescription)
        }
    }

    public func before(_ call: ToolCall) async -> String? {
        for hook in hooks where hook.event == .beforeTool && hook.matches(call.name) {
            let (status, output) = await run(hook, input: Self.input(.beforeTool, call))
            if status == 2 { return output.isEmpty ? "`\(hook.command)` said no." : output }
        }
        return nil
    }

    public func after(_ call: ToolCall, result: ToolResult) async -> ToolResult {
        var notes: [String] = []
        for hook in hooks where hook.event == .afterTool && hook.matches(call.name) {
            let (status, output) = await run(hook, input: Self.input(.afterTool, call, result: result))
            guard !output.isEmpty || status != 0 else { continue }
            notes.append("`\(hook.command)`" + (status == 0 ? "" : " ended with status \(status)") + (output.isEmpty ? "." : ":\n" + output))
        }
        guard !notes.isEmpty else { return result }
        return ToolResult(result.content + "\n\nAfter this call, hooks the user set said:\n" + notes.joined(separator: "\n\n"), isError: result.isError)
    }
}
