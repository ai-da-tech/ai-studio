import Foundation

/// Something a project can run: a VS Code task, a Makefile target, a package script, or a language's usual
/// command such as `go run .` — found in the project's files, run on its host.
public struct RunConfiguration: Identifiable, Hashable, Sendable {
    public enum Source: String, Sendable, CaseIterable {
        case vscode, compose, make, npm, go, cargo, flutter, dart, dotnet, swift, python, java, kotlin, shell

        public var title: String {
            switch self {
            case .vscode: "VS Code tasks"
            case .compose: "Docker Compose"
            case .make: "Makefile"
            case .npm: "Package scripts"
            case .go: "Go"
            case .cargo: "Cargo"
            case .flutter: "Flutter"
            case .dart: "Dart"
            case .dotnet: ".NET"
            case .swift: "Swift"
            case .python: "Python"
            case .java: "Java"
            case .kotlin: "Kotlin"
            case .shell: "Shell scripts"
            }
        }
    }

    /// One command of a configuration: a task's dependencies run as steps before it.
    public struct Step: Hashable, Sendable {
        public var command: String
        /// Where it runs, as the host sees it.
        public var folder: String
        public var environment: [String: String]

        public init(command: String, folder: String, environment: [String: String] = [:]) {
            self.command = command
            self.folder = folder
            self.environment = environment
        }
    }

    public var name: String
    public var source: Source
    /// The folder of the file it came from, relative to the repository; empty for the repository itself.
    public var place: String
    public var steps: [Step]
    /// Ports on localhost the run serves once it is up — a container's published ones — to tell when it is ready.
    public var readyPorts: [Int]

    public init(name: String, source: Source, place: String = "", steps: [Step], readyPorts: [Int] = []) {
        self.name = name
        self.source = source
        self.place = place
        self.steps = steps
        self.readyPorts = readyPorts
    }

    public var id: String { "\(source.rawValue)|\(place)|\(name)" }

    /// The name with the folder it belongs to, where several folders have the same commands.
    public var title: String {
        place.isEmpty || source == .vscode ? name : "\(name) · \((place as NSString).lastPathComponent)"
    }

    /// The command that runs last, as the menu shows it.
    public var command: String { steps.last?.command ?? "" }

    /// Where the script starts.
    public var folder: String { steps.first?.folder ?? "/" }

    /// All steps as one POSIX shell script: each in its folder with its variables, stopping at the first that fails.
    public var script: String {
        steps.map { step in
            var parts = ["cd \(Self.quote(step.folder))"]
            for (key, value) in step.environment.sorted(by: { $0.key < $1.key }) where Self.isName(key) {
                // `${NAME}` (VS Code's `${env:NAME}`) is the shell's to fill in; anything else is taken as written.
                parts.append("export \(key)=\(value.contains("${") ? Self.doubleQuote(value) : Self.quote(value))")
            }
            parts.append(step.command)
            return steps.count == 1 ? parts.joined(separator: " && ") : "(" + parts.joined(separator: " && ") + ")"
        }
        .joined(separator: " && ")
    }

    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Double quotes, which leave `$` to the shell.
    static func doubleQuote(_ word: String) -> String {
        "\"" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "`", with: "\\`") + "\""
    }

    /// A word that needs no quoting for the shell.
    static func isPlain(_ word: String) -> Bool {
        !word.isEmpty && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:,@%+".contains($0) }
    }

    static func isName(_ key: String) -> Bool {
        guard let first = key.first, first.isLetter || first == "_" else { return false }
        return key.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
    }
}
