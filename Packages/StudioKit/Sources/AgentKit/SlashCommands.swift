import Foundation

/// A command typed in the message field after `/`, run by AI Studio itself and never sent to the model: `/new`,
/// `/model opus`, `/compact`. The app says which are there and what each does; this reads what was typed.
public struct SlashCommand: Sendable, Hashable, Identifiable {
    /// Its name, without the `/`, in lower case.
    public var name: String
    /// What it takes after its name, for people ("name", "level"); nil when it takes nothing.
    public var argument: String?
    /// What it does, in a line.
    public var summary: String
    /// Values its argument may take, to offer as it is typed; empty offers none.
    public var choices: [String]

    public var id: String { name }

    public init(_ name: String, argument: String? = nil, summary: String, choices: [String] = []) {
        self.name = name.lowercased()
        self.argument = argument
        self.summary = summary
        self.choices = choices
    }
}

/// What a message typed in the field is: text for the agent, a command, or a command AI Studio doesn't have.
public enum SlashInput: Sendable, Equatable {
    /// Sent to the agent as it is.
    case text(String)
    /// A known command, with what followed its name, trimmed.
    case command(String, argument: String)
    /// `/name` where no command has that name: nothing is sent.
    case unknown(String)
}

/// One line of the list over the field while a command is typed: a command, or a value for its argument.
public struct SlashCompletion: Sendable, Hashable, Identifiable {
    /// What the line shows first: `/model` or a value.
    public var title: String
    public var detail: String
    /// The message field's text once the line is taken.
    public var replacement: String
    /// Whether the text taken is a whole command that can run at once: one without an argument, or with its value.
    public var isComplete: Bool

    public var id: String { replacement }

    public init(title: String, detail: String, replacement: String, isComplete: Bool) {
        self.title = title
        self.detail = detail
        self.replacement = replacement
        self.isComplete = isComplete
    }
}

public enum SlashCommands {
    /// Reads what was typed. Only a message that starts with `/` and a command's name is a command; one that starts
    /// with a space or `//` is sent as text (with one `/` less), and so is a path such as `/usr/bin` — a first word
    /// with another `/` or a dot in it. `/word` that names no command is `unknown`, so a mistyped command isn't sent.
    public static func parse(_ text: String, commands: [SlashCommand]) -> SlashInput {
        if text.hasPrefix("//") { return .text(String(text.dropFirst())) }
        guard text.hasPrefix("/") else { return .text(text) }
        let body = text.dropFirst()
        let word = body.prefix { !$0.isWhitespace }
        guard !word.isEmpty, isName(word) else { return .text(text) }
        let name = word.lowercased()
        guard commands.contains(where: { $0.name == name }) else { return .unknown(name) }
        let argument = body.dropFirst(word.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return .command(name, argument: argument)
    }

    /// Letters, digits, `-` and `_`, starting with a letter: what a command's name looks like.
    static func isName(_ word: Substring) -> Bool {
        guard let first = word.first, first.isLetter else { return false }
        return word.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// The list over the field for `draft`: commands whose name starts with what follows `/`, or once a command's
    /// name and a space are typed, the values of its argument that start with what follows. Empty when the draft
    /// isn't a command being typed.
    public static func completions(for draft: String, commands: [SlashCommand], limit: Int = 12) -> [SlashCompletion] {
        guard draft.hasPrefix("/"), !draft.hasPrefix("//"), !draft.contains("\n") else { return [] }
        let body = draft.dropFirst()
        let word = body.prefix { !$0.isWhitespace }
        if word.count == body.count {
            // Still the name.
            guard word.isEmpty || isName(word) else { return [] }
            let typed = word.lowercased()
            // A name typed out whole first: `/mode` isn't taken for `/model`.
            let matching = commands.filter { $0.name == typed } + commands.filter { $0.name != typed && $0.name.hasPrefix(typed) }
            return matching.prefix(limit).map { command in
                SlashCompletion(title: "/" + command.name + (command.argument.map { " <\($0)>" } ?? ""), detail: command.summary,
                                replacement: "/" + command.name + (command.argument == nil ? "" : " "), isComplete: command.argument == nil)
            }
        }
        let name = word.lowercased()
        guard let command = commands.first(where: { $0.name == name }), !command.choices.isEmpty else { return [] }
        let typed = body.dropFirst(word.count).drop { $0.isWhitespace }
        // Past the argument's first word: nothing more to offer.
        guard !typed.contains(where: \.isWhitespace) else { return [] }
        let lower = typed.lowercased()
        let matching = command.choices.filter { $0.lowercased().hasPrefix(lower) }
            + command.choices.filter { !$0.lowercased().hasPrefix(lower) && !lower.isEmpty && $0.lowercased().contains(lower) }
        // A value typed out whole needs no list.
        if matching.count == 1, matching[0].lowercased() == lower { return [] }
        return matching.prefix(limit).map { value in
            SlashCompletion(title: value, detail: "/" + command.name, replacement: "/" + command.name + " " + value, isComplete: true)
        }
    }

    /// What a name typed after a command picks among things that each have names: the one named exactly (case
    /// aside), else the only one whose name contains it; several such are `ambiguous`.
    public enum Pick<Item> {
        case one(Item)
        case ambiguous([Item])
        case none
    }

    public static func pick<Item>(_ typed: String, among items: [Item], names: (Item) -> [String]) -> Pick<Item> {
        let typed = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty else { return .none }
        let exact = items.filter { names($0).contains { $0.lowercased() == typed } }
        if exact.count == 1 { return .one(exact[0]) }
        if exact.count > 1 { return .ambiguous(exact) }
        let partial = items.filter { names($0).contains { $0.lowercased().contains(typed) } }
        switch partial.count {
        case 0: return .none
        case 1: return .one(partial[0])
        default: return .ambiguous(partial)
        }
    }
}
