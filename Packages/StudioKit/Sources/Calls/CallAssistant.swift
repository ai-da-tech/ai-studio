import Dictation
import Foundation

/// A task the agent found in a call, for the user to keep or drop before it becomes a project's task.
public struct ProposedTask: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var title: String
    public var details: String
    /// Whose it is, as said: "me" for the user, else a name or "others".
    public var owner: String

    public init(id: UUID = UUID(), title: String, details: String = "", owner: String = "me") {
        self.id = id
        self.title = title
        self.details = details
        self.owner = owner
    }

    /// The user's own: what they said they would do, or were asked to.
    public var isMine: Bool { ["me", "i", "я", "user", ""].contains(owner.lowercased().trimmingCharacters(in: .whitespaces)) }

    private enum CodingKeys: String, CodingKey { case title, details, owner }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        details = try container.decodeIfPresent(String.self, forKey: .details) ?? ""
        owner = try container.decodeIfPresent(String.self, forKey: .owner) ?? "me"
    }
}

/// What an agent is asked during and after a call: a hint on what was said last or on words the user selected, the
/// summary of the whole call, and the tasks that came of it (the prompts are nimb's Call Assistant's, made AI Studio's).
public enum CallAssistant {
    /// A line of the transcript as the prompts read it.
    public struct Line: Sendable, Equatable {
        public var speaker: Speaker
        public var text: String

        public init(speaker: Speaker, text: String) {
            self.speaker = speaker
            self.text = text
        }
    }

    /// The transcript as the agent reads it: `ME:` and `THEM:` lines, the last `limit` of them.
    public static func transcript(_ lines: [Line], limit: Int? = nil) -> String {
        let shown = limit.map { Array(lines.suffix($0)) } ?? lines
        return shown.map { ($0.speaker == .me ? "ME: " : "THEM: ") + $0.text }.joined(separator: "\n")
    }

    private static let listening = """
    You are the user's silent assistant during a live call. ME is the user, THEM is everyone else on it. The transcript \
    comes from on-device speech recognition: words are often misheard or split wrongly. Work out what was really said \
    from the sound of the words and the context, and never comment on the transcript's quality.

    """

    /// A hint while the call goes on. With `quote`, on the words the user selected, right now; without, on what the
    /// others said last — the agent answers exactly `-` when nothing would help.
    public static func hint(_ lines: [Line], quote: String? = nil, topic: String = "", earlier: [String] = []) -> (system: String, user: String) {
        var system = listening
        if quote != nil {
            system += """
            The user selected part of the transcript and wants help with exactly that, right now. Give what they can use at once:
            - A question or request to the user: a ready answer to say aloud, in the first person, natural spoken language, \
            2–4 sentences, concrete (facts, numbers, an example from practice). Then at most two short bullets with points worth adding.
            - A term, name, technology or claim: what it is in one or two sentences, and what to say about it.
            - Anything else: the most useful thing to say or ask next.
            """
        } else {
            system += """
            Look at what THEM said last. If it is a question to the user or something they should react to, give a ready \
            answer to say aloud (first person, 2–3 sentences, concrete), then at most two short bullets. If nothing useful \
            can be said, reply with exactly: -
            """
        }
        system += """


        Be specific to this conversation, never generic advice. No preamble, do not restate the question, do not repeat \
        earlier hints. Markdown, short; bold the key phrase. Write in the language of the call.
        """
        if !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { system += "\n\nWhat the call is about, from the user: " + topic }
        var user = "<transcript>\n" + transcript(lines, limit: 80) + "\n</transcript>"
        let earlier = earlier.suffix(4).filter { !$0.isEmpty }
        if !earlier.isEmpty { user += "\n\n<earlier_hints>\n" + earlier.joined(separator: "\n---\n") + "\n</earlier_hints>" }
        if let quote { user += "\n\n<selected>\n" + quote + "\n</selected>\n\nHelp me with the selected part." }
        return (system, user)
    }

    /// The hint as shown, or nil when the agent had nothing to say.
    public static func cleaned(_ answer: String) -> String? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: "-—–.*` ")).uppercased()
        guard !text.isEmpty, !bare.isEmpty, bare != "NONE" else { return nil }
        return text
    }

    /// The summary of the whole call, when it is over.
    public static func summary(_ lines: [Line], topic: String = "", hints: [String] = []) -> (system: String, user: String) {
        let system = """
        You sum up calls from their transcript. ME is the user; THEM is everyone else on the call, not told apart. The \
        transcript was made by speech recognition, so some words are wrong: read through them.
        Write in the transcript's language, in Markdown with "- " lists and **bold** headings, without tables:
        **In short** — two to four sentences.
        **Decisions** — what was agreed.
        **Action items** — who does what, by when, as said.
        **Open questions** — what was left unanswered.
        Leave out a heading with nothing under it. Don't invent anything that wasn't said.
        """
        var user = ""
        if !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { user += "What the call was about: " + topic + "\n\n" }
        user += "<transcript>\n" + transcript(lines) + "\n</transcript>"
        if !hints.isEmpty { user += "\n\nHints the user was given during the call, for context only:\n" + hints.joined(separator: "\n---\n") }
        return (system, user)
    }

    /// The tasks that came of the call, as a JSON list the agent writes and `tasks(from:)` reads.
    public static func tasks(_ lines: [Line], summary: String, topic: String = "", project: String? = nil) -> (system: String, user: String) {
        var system = """
        You turn a call into tasks for a project's task board. ME is the user; THEM is everyone else. The transcript was \
        made by speech recognition, so some words are wrong.
        Find the concrete pieces of work that came of the call: what ME promised or was asked to do, and what others \
        will do that ME should track. One task per piece of work; nothing vague, nothing already done during the call.
        Answer with only a JSON array, no prose, no code fence:
        [{"title": "…", "details": "…", "owner": "me"}]
        - title: an imperative line under 80 characters, as a task's title.
        - details: what exactly, why, any names, numbers and dates said, in two to five sentences.
        - owner: "me" for the user's own, else the person's name as said, or "others".
        Write in the language of the call. An empty array when nothing came of it.
        """
        if let project, !project.isEmpty { system += "\nThe tasks go to the project “\(project)”: leave out work that has nothing to do with it." }
        var user = ""
        if !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { user += "What the call was about: " + topic + "\n\n" }
        if !summary.isEmpty { user += "<summary>\n" + summary + "\n</summary>\n\n" }
        user += "<transcript>\n" + transcript(lines) + "\n</transcript>"
        return (system, user)
    }

    /// The tasks in the agent's answer: the first JSON array in it, code fence or prose around it allowed; titles left
    /// empty are dropped.
    public static func tasks(from answer: String) -> [ProposedTask] {
        guard let start = answer.firstIndex(of: "["), let end = answer.lastIndex(of: "]"), start < end else { return [] }
        let json = Data(answer[start...end].utf8)
        guard let found = try? JSONDecoder().decode([ProposedTask].self, from: json) else { return [] }
        return found.compactMap { task in
            var task = task
            task.title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            task.details = task.details.trimmingCharacters(in: .whitespacesAndNewlines)
            return task.title.isEmpty ? nil : task
        }
    }
}
