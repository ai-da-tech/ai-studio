import AgentKit
import CodeEditing
import SwiftUI

/// Show only the files reported by the project's current agent turns.
struct AgentEditorActivity: View {
    let workspace: TaskWorkspace
    let roots: [URL]

    private struct Entry {
        let agent: String
        let path: String
        let line: Int?
        let running: Bool
    }

    private var entries: [Entry] {
        var result: [Entry] = []
        for session in workspace.sessions.values where session.isRunning {
            guard let turn = session.turns.last else { continue }
            var seen: Set<String> = []
            for step in turn.transcript.steps.reversed() where step.state == .running || step.state == .done {
                if step.state == .running, step.changes.isEmpty,
                   ["edit", "write", "edit_file", "write_file", "str_replace"].contains(step.tool.lowercased()),
                   !step.subject.isEmpty, seen.insert(step.subject).inserted {
                    result.append(.init(agent: turn.agentID, path: step.subject, line: nil, running: true))
                }
                for change in step.changes where seen.insert(change.path).inserted {
                    let line: Int?
                    if let patch = change.patch {
                        line = Self.firstHunk(in: patch)
                    } else if let before = change.oldText {
                        var number = 1
                        for (a, b) in zip(before.utf8, change.newText.utf8) {
                            if a != b { break }
                            if a == 10 { number += 1 }
                        }
                        line = number
                    } else { line = 1 }
                    result.append(.init(agent: turn.agentID, path: change.path, line: line, running: step.state == .running))
                }
            }
        }
        return result
    }

    private static func firstHunk(in patch: String) -> Int? {
        var result: Int?
        patch.enumerateLines { header, stop in
            guard header.hasPrefix("@@ ") else { return }
            result = header.split(separator: " ").dropFirst(2).first.flatMap { Int($0.dropFirst().prefix(while: \.isNumber)) }
            stop = true
        }
        return result
    }

    private func resolve(_ path: String) -> URL? {
        let url: URL
        if path.hasPrefix("/") { url = URL(filePath: path) }
        else if roots.count == 1, let root = roots.first { url = root.appending(path: path) }
        else { return nil }
        return roots.contains { url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") } ? url : nil
    }

    var body: some View {
        let list = entries
        if !list.isEmpty {
            Menu {
                ForEach(list.indices, id: \.self) { i in
                    let item = list[i]
                    let url = resolve(item.path)
                    Button {
                        if let url {
                            workspace.languages.go(to: EditorLocation(path: url.path(percentEncoded: false),
                                                                      line: max(0, (item.line ?? 1) - 1), character: 0))
                        }
                    } label: {
                        let suffix = item.line.map { ":\($0)" } ?? ""
                        Label {
                            Text(verbatim: "@\(item.agent) · \(item.path)\(suffix)")
                        } icon: { Image(systemName: item.running ? "pencil" : "checkmark") }
                    }.disabled(url == nil)
                }
            } label: { Label("Agent Changes", systemImage: "sparkles") }
            .fixedSize()
        }
    }
}
