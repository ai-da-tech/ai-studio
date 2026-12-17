import Foundation

/// A word of a shell command with its quotes taken off; `dynamic` when the shell expands something in it.
fileprivate struct Word {
    var text: String
    var dynamic: Bool
}

/// A variable's value as a script sets it: known, or only known when the shell expands it (`${HOME}`, `$(…)`).
public enum ScriptValue: Equatable, Sendable {
    case value(String)
    case dynamic

    /// A value of a run configuration's environment: only `${` is the shell's to fill in (`RunConfiguration.script`).
    static func configured(_ value: String) -> ScriptValue {
        value.contains("${") ? .dynamic : .value(value)
    }
}

/// One use of the docker command in a shell script: which engine it asks for, as far as the script says.
public struct DockerInvocation: Equatable, Sendable {
    /// The program as written: `docker` or `docker-compose`.
    public var program: String
    /// `-H` / `--host`.
    public var host: ScriptValue?
    /// `--context` / `-c`.
    public var context: ScriptValue?
    /// The variables the script itself has set at this point, inline or by `export`; an empty value is unset.
    public var environment: [String: ScriptValue]
    /// Whether it talks to the engine at all: `docker --version`, `docker login` and `docker compose config` don't.
    public var needsEngine: Bool
}

/// What a script does with docker, colima and docker's contexts.
public struct DockerScript: Equatable, Sendable {
    public var invocations: [DockerInvocation] = []
    /// The script starts or stops Colima itself, or switches docker's context (`docker context use`): what its docker
    /// commands will talk to isn't what it was when the run started.
    public var managesEngine = false
    /// The variables that pick the engine, as the script leaves them.
    public var environment: [String: ScriptValue] = [:]

    /// Whether `script` runs docker — `docker`, `docker compose`, `docker-compose` — as a command, not as part of
    /// another word, an argument or a string.
    public static func uses(_ script: String) -> Bool {
        !analyze(script).invocations.isEmpty
    }

    /// The names whose values pick the engine; the script's assignments of other variables don't matter here.
    static let relevant: Set<String> = ["DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG", "COLIMA_HOME", "XDG_CONFIG_HOME"]

    /// Reads a shell script the way a person would to tell which docker engines it calls: commands separated by
    /// `;` `&&` `||` `|` `&` and new lines, inside `$(…)`, backticks and parentheses, and in `sh -c '…'`. Quotes are
    /// understood, comments skipped, and the commands behind `time`, `exec`, `command`, `nohup` and `env` are seen.
    /// Not understood: aliases, functions, `xargs docker`, `sudo docker` (root has its own environment), variables
    /// set by files the script sources.
    ///
    /// `environment` is what the script starts with: a run configuration's exports.
    public static func analyze(_ script: String, environment: [String: ScriptValue] = [:]) -> DockerScript {
        var result = DockerScript()
        var env = environment
        scan(script, env: &env, into: &result, depth: 0)
        result.environment = env
        return result
    }

    // MARK: Scanning

    private static func scan(_ script: String, env: inout [String: ScriptValue], into result: inout DockerScript, depth: Int) {
        for command in commands(in: script) {
            interpret(command, env: &env, into: &result, depth: depth)
        }
    }

    private enum Quote { case none, single, double }

    /// The simple commands of a script, each as its words with quotes removed.
    private static func commands(in script: String) -> [[Word]] {
        var commands: [[Word]] = []
        var words: [Word] = []
        var word = ""
        var inWord = false
        var dynamic = false
        var quote = Quote.none
        var nested: [Quote] = []
        var backtick: Quote?
        let characters = Array(script)
        var index = 0

        func endWord() {
            if inWord { words.append(Word(text: word, dynamic: dynamic)) }
            word = ""
            inWord = false
            dynamic = false
        }
        func endCommand() {
            endWord()
            if !words.isEmpty { commands.append(words) }
            words = []
        }

        while index < characters.count {
            let c = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            switch quote {
            case .single:
                if c == "'" { quote = .none } else { word.append(c) }
            case .double, .none:
                if quote == .double, c == "\"" {
                    quote = .none
                } else if c == "\\" {
                    // A backslash before a new line joins the lines; elsewhere it quotes the next character
                    // (inside double quotes only a few).
                    if let next {
                        if next == "\n" {
                            index += 1
                        } else if quote == .none || "\"\\$`".contains(next) {
                            word.append(next)
                            inWord = true
                            index += 1
                        } else {
                            word.append(c)
                            inWord = true
                        }
                    }
                } else if c == "$", next == "(" {
                    endCommand()
                    nested.append(quote)
                    quote = .none
                    index += 1
                } else if c == "`" {
                    endCommand()
                    if let saved = backtick {
                        quote = saved
                        backtick = nil
                    } else {
                        backtick = quote
                        quote = .none
                    }
                } else if c == "$" {
                    dynamic = true
                    inWord = true
                    word.append(c)
                } else if quote == .double {
                    word.append(c)
                    inWord = true
                } else {
                    switch c {
                    case "'":
                        quote = .single
                        inWord = true
                    case "\"":
                        quote = .double
                        inWord = true
                    case " ", "\t":
                        endWord()
                    case "\n", ";", "&", "|":
                        endCommand()
                    case "(":
                        endCommand()
                        nested.append(.none)
                    case ")":
                        endCommand()
                        quote = nested.popLast() ?? .none
                    case "#" where !inWord:
                        while index < characters.count, characters[index] != "\n" { index += 1 }
                        index -= 1
                    default:
                        word.append(c)
                        inWord = true
                    }
                }
            }
            index += 1
        }
        endCommand()
        return commands
    }

    /// Words that only lead to the command word.
    private static let prefixes: Set<String> = ["if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "time", "exec", "command", "builtin", "nohup"]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]

    fileprivate static func assignment(_ word: Word) -> (name: String, value: ScriptValue)? {
        guard let equals = word.text.firstIndex(of: "="), equals != word.text.startIndex else { return nil }
        let name = String(word.text[..<equals])
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), !(name.first?.isNumber ?? true) else { return nil }
        return (name, word.dynamic ? .dynamic : .value(String(word.text[word.text.index(after: equals)...])))
    }

    private static func interpret(_ words: [Word], env: inout [String: ScriptValue], into result: inout DockerScript, depth: Int) {
        var index = 0
        var inline: [String: ScriptValue] = [:]
        // Assignments and the words that only lead to the command.
        while index < words.count {
            let word = words[index]
            if let (name, value) = assignment(word) {
                inline[name] = value
            } else if prefixes.contains(word.text) {
                // keep looking
            } else if word.text == "env" {
                // `env A=b docker …`: its assignments are inline; any option of its changes more than this reads.
                index += 1
                while index < words.count, let (name, value) = assignment(words[index]) {
                    inline[name] = value
                    index += 1
                }
                if index < words.count, words[index].text.hasPrefix("-") { return }
                continue
            } else {
                break
            }
            index += 1
        }
        // Assignments alone, `export` and `unset` change the script's environment from here on.
        func persist(_ name: String, _ value: ScriptValue) {
            if relevant.contains(name) { env[name] = value }
        }
        guard index < words.count else {
            for (name, value) in inline { persist(name, value) }
            return
        }
        let command = words[index].text
        let arguments = Array(words[(index + 1)...])
        let program = (command as NSString).lastPathComponent
        switch program {
        case "export", "declare", "typeset", "readonly", "local":
            for (name, value) in inline { persist(name, value) }
            for argument in arguments { if let (name, value) = assignment(argument) { persist(name, value) } }
        case "unset":
            for argument in arguments where relevant.contains(argument.text) { env[argument.text] = .value("") }
        case "colima":
            result.managesEngine = true
        case "docker", "docker-compose":
            var effective = env
            for (name, value) in inline where relevant.contains(name) { effective[name] = value }
            if let invocation = DockerInvocation(program: program, arguments: arguments, environment: effective, managesEngine: &result.managesEngine) {
                result.invocations.append(invocation)
            }
        case _ where shells.contains(program) && depth < 3:
            // `sh -c 'docker ps'`: the string is a script of its own, with the environment of here.
            guard let flag = arguments.firstIndex(where: { $0.text.hasPrefix("-") && $0.text.dropFirst().contains("c") && !$0.text.hasPrefix("--") }),
                  flag + 1 < arguments.count else { return }
            var nested = env
            for (name, value) in inline where relevant.contains(name) { nested[name] = value }
            scan(arguments[flag + 1].text, env: &nested, into: &result, depth: depth + 1)
        default:
            break
        }
    }
}

extension DockerInvocation {
    /// Options that take a value in the next word (or after `=`), of docker and of docker compose.
    private static let valued: Set<String> = [
        "-H", "--host", "-c", "--context", "-l", "--log-level", "--config", "--tlscacert", "--tlscert", "--tlskey",
        "-f", "--file", "-p", "--project-name", "--project-directory", "--profile", "--env-file", "--ansi", "--parallel", "--progress",
    ]

    /// The words of a command line up to its subcommand: options with their values.
    private static func options(_ arguments: ArraySlice<Word>, program: String)
        -> (host: ScriptValue?, context: ScriptValue?, subcommand: Int?, versionOnly: Bool) {
        var host: ScriptValue?
        var context: ScriptValue?
        var versionOnly = false
        var index = arguments.startIndex
        func value(_ word: Word, _ text: String) -> ScriptValue { word.dynamic ? .dynamic : .value(text) }
        while index < arguments.endIndex {
            let word = arguments[index]
            let text = word.text
            guard text.hasPrefix("-"), text != "-" else { return (host, context, index, versionOnly) }
            if text == "--" { return (host, context, index + 1 < arguments.endIndex ? index + 1 : nil, versionOnly) }
            var name = text
            var inline: String?
            if text.hasPrefix("--"), let equals = text.firstIndex(of: "=") {
                name = String(text[..<equals])
                inline = String(text[text.index(after: equals)...])
            } else if !text.hasPrefix("--"), text.count > 2, valued.contains(String(text.prefix(2))) {
                // `-Hunix:///x`
                name = String(text.prefix(2))
                inline = String(text.dropFirst(2))
            }
            if ["--version", "-v", "--help", "-h"].contains(name) { versionOnly = true }
            var given: ScriptValue?
            if valued.contains(name) {
                if let inline {
                    given = value(word, inline)
                } else if index + 1 < arguments.endIndex {
                    index += 1
                    given = value(arguments[index], arguments[index].text)
                }
            }
            if name == "-H" || name == "--host" { host = given }
            if name == "-c" || name == "--context" { context = given }
            index += 1
        }
        return (host, context, nil, versionOnly)
    }

    /// The invocation of docker (or docker-compose) with these arguments; nil when it can't be read.
    fileprivate init?(program: String, arguments words: [Word], environment: [String: ScriptValue], managesEngine: inout Bool) {
        let arguments = words[...]
        var found = Self.options(arguments, program: program)
        var needsEngine = true
        var subcommand = found.subcommand.map { arguments[$0].text }
        if program == "docker", subcommand == "compose", let at = found.subcommand {
            // `docker compose -f x up`: its own options come between; docker's flags before it still decide the engine.
            let inner = Self.options(arguments[(at + 1)...], program: "compose")
            if inner.host != nil || inner.context != nil { found.host = inner.host ?? found.host; found.context = inner.context ?? found.context }
            subcommand = inner.subcommand.map { arguments[$0].text }
            if found.versionOnly || inner.versionOnly { needsEngine = false }
            if subcommand == nil || ["version", "config", "help", "completion"].contains(subcommand ?? "") { needsEngine = false }
        } else if program == "docker-compose" {
            if found.versionOnly || subcommand == nil || ["version", "config", "help"].contains(subcommand ?? "") { needsEngine = false }
        } else {
            if found.versionOnly || subcommand == nil || ["context", "login", "logout", "help", "completion"].contains(subcommand ?? "") { needsEngine = false }
            if subcommand == "context", let at = found.subcommand,
               arguments[(at + 1)...].contains(where: { ["use", "rm", "create", "import", "update"].contains($0.text) }) {
                managesEngine = true
            }
        }
        self.init(program: program, host: found.host, context: found.context, environment: environment, needsEngine: needsEngine)
    }
}
