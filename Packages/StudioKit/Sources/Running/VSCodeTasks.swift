import Foundation

/// VS Code's `.vscode/tasks.json`: shell and process tasks with their folders, variables and dependencies.
/// Only what a command line needs is read; problem matchers and presentation are VS Code's own.
enum VSCodeTasks {
    static func parse(_ text: String, workspace: String) -> [RunConfiguration] {
        guard let data = JSONC.plain(text).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tasks = root["tasks"] as? [[String: Any]] else { return [] }
        let shared = Options(root["options"] as? [String: Any], workspace: workspace)
        var byLabel: [String: (task: [String: Any], options: Options)] = [:]
        var labels: [String] = []
        for task in tasks {
            let merged = merging(task, platform: task["osx"] as? [String: Any])
            guard let label = (merged["label"] ?? merged["taskName"]) as? String else { continue }
            byLabel[label] = (merged, Options(merged["options"] as? [String: Any], workspace: workspace, inheriting: shared))
            labels.append(label)
        }
        return labels.compactMap { root in
            var steps: [RunConfiguration.Step] = []
            var visiting: Set<String> = []
            func add(_ label: String) {
                guard let entry = byLabel[label], visiting.insert(label).inserted else { return }
                for dependency in dependencies(entry.task) { add(dependency) }
                // A container a task depends on starts in the background and is waited for; the task itself
                // runs in the foreground, its output in the run's tab.
                guard let line = command(entry.task, workspace: workspace, background: label != root) else { return }
                let step = RunConfiguration.Step(command: line, folder: entry.options.cwd ?? workspace, environment: entry.options.env)
                if !steps.contains(step) { steps.append(step) }
            }
            add(root)
            let ports = byLabel[root].map { ContainerRun.readyPorts(of: $0.task, workspace: workspace) } ?? []
            return steps.isEmpty ? nil : RunConfiguration(name: root, source: .vscode, place: ".vscode", steps: steps, readyPorts: ports)
        }
    }

    /// The command line of a shell or process task; nil for tasks VS Code's extensions run, such as `npm` ones.
    static func command(_ task: [String: Any], workspace: String, background: Bool = false) -> String? {
        let type = task["type"] as? String ?? "process"
        // VS Code's container tools: their build, run and compose tasks become `docker` command lines.
        if type == "docker-build" { return ContainerRun.buildCommand(task, workspace: workspace) }
        if type == "docker-run" { return ContainerRun.runCommand(task, workspace: workspace, background: background) }
        if type == "docker-compose" { return ComposeFile.command(task, workspace: workspace, background: background) }
        guard type == "shell" || type == "process", let command = word(task["command"]) else { return nil }
        let expanded = Variables.expand(command, workspace: workspace)
        let args = (task["args"] as? [Any] ?? []).compactMap(word).map { Variables.expand($0, workspace: workspace) }
        if type == "shell" {
            // A shell task's command is a command line already; its arguments are words.
            return ([expanded] + args.map { RunConfiguration.isPlain($0) ? $0 : RunConfiguration.quote($0) }).joined(separator: " ")
        }
        return ([expanded] + args).map { RunConfiguration.isPlain($0) ? $0 : RunConfiguration.quote($0) }.joined(separator: " ")
    }

    /// A string, or VS Code's quoted form `{ "value": …, "quoting": … }`, or an array of words.
    private static func word(_ value: Any?) -> String? {
        switch value {
        case let string as String: string
        case let quoted as [String: Any]: quoted["value"] as? String
        case let parts as [String]: parts.joined(separator: " ")
        default: nil
        }
    }

    private static func dependencies(_ task: [String: Any]) -> [String] {
        switch task["dependsOn"] {
        case let one as String: [one]
        case let many as [String]: many
        default: []
        }
    }

    /// A task with its macOS overrides on top.
    private static func merging(_ task: [String: Any], platform: [String: Any]?) -> [String: Any] {
        guard let platform else { return task }
        var merged = task
        for (key, value) in platform {
            if key == "options", let base = task["options"] as? [String: Any], let extra = value as? [String: Any] {
                merged[key] = base.merging(extra) { _, new in new }
            } else {
                merged[key] = value
            }
        }
        return merged
    }

    private struct Options {
        var cwd: String?
        var env: [String: String] = [:]

        init(_ options: [String: Any]?, workspace: String, inheriting shared: Options? = nil) {
            cwd = (options?["cwd"] as? String).map { Variables.expand($0, workspace: workspace) } ?? shared?.cwd
            env = shared?.env ?? [:]
            for (key, value) in options?["env"] as? [String: Any] ?? [:] {
                if let value = value as? String { env[key] = Variables.expand(value, workspace: workspace) }
            }
        }
    }
}

/// VS Code's `${…}` variables that make sense outside the editor.
package enum Variables {
    package static func expand(_ text: String, workspace: String) -> String {
        guard text.contains("${") else { return text }
        var result = text
            .replacingOccurrences(of: "${workspaceFolder:\((workspace as NSString).lastPathComponent)}", with: workspace)
            .replacingOccurrences(of: "${workspaceFolder}", with: workspace)
            .replacingOccurrences(of: "${workspaceRoot}", with: workspace)
            .replacingOccurrences(of: "${workspaceFolderBasename}", with: (workspace as NSString).lastPathComponent)
            .replacingOccurrences(of: "${pathSeparator}", with: "/")
            .replacingOccurrences(of: "${/}", with: "/")
        // `${env:NAME}` becomes the shell's own `$NAME`.
        while let start = result.range(of: "${env:"), let end = result.range(of: "}", range: start.upperBound..<result.endIndex) {
            result.replaceSubrange(start.lowerBound..<end.upperBound, with: "${\(result[start.upperBound..<end.lowerBound])}")
        }
        return result
    }
}

/// JSON with comments and trailing commas, as VS Code writes it, made plain JSON.
package enum JSONC {
    package static func plain(_ text: String) -> String {
        withoutTrailingCommas(withoutComments(text))
    }

    private static func withoutComments(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        var index = 0
        var inString = false
        while index < chars.count {
            let char = chars[index]
            let next = index + 1 < chars.count ? chars[index + 1] : nil
            if inString {
                out.append(char)
                if char == "\\", let next { out.append(next); index += 2; continue }
                if char == "\"" { inString = false }
                index += 1
            } else if char == "/", next == "/" {
                while index < chars.count, chars[index] != "\n" { index += 1 }
            } else if char == "/", next == "*" {
                index += 2
                while index < chars.count, !(chars[index] == "*" && index + 1 < chars.count && chars[index + 1] == "/") { index += 1 }
                index += 2
            } else {
                if char == "\"" { inString = true }
                out.append(char)
                index += 1
            }
        }
        return out
    }

    /// Drops a comma that only whitespace separates from the `}` or `]` after it.
    private static func withoutTrailingCommas(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        var inString = false
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if inString {
                if char == "\\", index + 1 < chars.count { out.append(char); out.append(chars[index + 1]); index += 2; continue }
                if char == "\"" { inString = false }
            } else if char == "\"" {
                inString = true
            } else if char == "," {
                var ahead = index + 1
                while ahead < chars.count, chars[ahead].isWhitespace { ahead += 1 }
                if ahead < chars.count, chars[ahead] == "}" || chars[ahead] == "]" { index += 1; continue }
            }
            out.append(char)
            index += 1
        }
        return out
    }
}
