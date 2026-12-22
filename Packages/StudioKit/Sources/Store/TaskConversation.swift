import Foundation

extension ProjectTask {
    /// Full message text, independent of the timeline's pagination and collapsed tool steps.
    public func conversationText(entries: [TaskEntry], live: [TaskEntry]) -> String {
        struct Message: Hashable {
            let agent: String
            let prompt: String
            let answer: String
        }
        var parts = [title]
        if details != title, !details.isEmpty { parts.append(details) }
        var saved: [Message: Int] = [:]
        let start = live.first?.at ?? .distantFuture
        for entry in entries {
            if case .turn(let agent, let prompt, let answer, _, _, _) = entry.kind, entry.at >= start {
                saved[Message(agent: agent, prompt: prompt, answer: answer), default: 0] += 1
            }
        }
        let unsaved = live.filter { entry in
            guard case .turn(let agent, let prompt, let answer, _, _, _) = entry.kind else { return true }
            let key = Message(agent: agent, prompt: prompt, answer: answer)
            guard let count = saved[key], count > 0 else { return true }
            saved[key] = count - 1
            return false
        }
        for entry in (entries + unsaved).sorted(by: { $0.at < $1.at }) {
            switch entry.kind {
            case .turn(let agent, let prompt, let answer, _, let error, _):
                if !prompt.isEmpty { parts.append(prompt) }
                let reply = [answer, error ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
                if !reply.isEmpty { parts.append("@\(agent)\n\(reply)") }
            case .trackerComment(_, let author, let text):
                parts.append("\(author)\n\(text)")
            default: break
            }
        }
        return parts.joined(separator: "\n\n")
    }
}
