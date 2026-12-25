import Environments
import Foundation

/// Cursor, Kiro and OpenCode: what their own command line prints, plus the dashboard link. Nothing is scraped from
/// a web session; none of them has a reset.
public struct CLILimitsReader: AgentLimitsProviding {
    let agent: CLIAgent
    let host: any ProjectHost

    public init(agent: CLIAgent, host: any ProjectHost) {
        self.agent = agent
        self.host = host
    }

    static func command(_ agent: CLIAgent) -> String? {
        switch agent {
        case .kiro: #"kiro-cli chat --no-interactive "/usage""#
        case .cursor: "cursor-agent status"
        case .opencode: "opencode stats"
        default: nil
        }
    }

    static func dashboard(_ agent: CLIAgent) -> URL? {
        switch agent {
        case .cursor: URL(string: "https://cursor.com/dashboard?tab=usage")
        case .opencode: URL(string: "https://opencode.ai/zen")
        case .kiro: URL(string: "https://app.kiro.dev/account/usage")
        default: nil
        }
    }

    public func readLimits() async throws -> AgentAccountLimits {
        var result = AgentAccountLimits(agent: agent, dashboard: Self.dashboard(agent))
        guard let command = Self.command(agent) else { return result }
        let output: CommandOutput
        do {
            output = try await host.run(agent.found(running: command), in: "/tmp", timeout: .seconds(45))
        } catch {
            result.state = .notAvailable(reason: error.localizedDescription)
            return result
        }
        let text = Self.clean(output.output)
        guard output.status == 0, !text.isEmpty else {
            result.state = .notAvailable(reason: text.isEmpty
                ? String(localized: "\(agent.name) printed no usage. Open the dashboard.") : String(text.prefix(300)))
            return result
        }
        switch agent {
        case .kiro: Self.parseKiro(text, into: &result)
        case .cursor: result.plan = Self.value(of: ["plan", "subscription"], in: text); result.rawText = text
        default: result.rawText = text
        }
        return result
    }

    /// Terminal escapes and carriage returns out of what a program printed.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Plan: Kiro Pro", "Credits: 123.4 of 1000 used", "Resets on 01/01": the lines of `/usage`, taken loosely.
    /// What doesn't fit stays as `rawText`, shown as printed.
    static func parseKiro(_ text: String, into result: inout AgentAccountLimits) {
        result.plan = value(of: ["plan"], in: text)
        let expression = /(?<used>\d+(?:\.\d+)?)\s*(?:of|\/)\s*(?<total>\d+(?:\.\d+)?)/
        if let match = text.firstMatch(of: expression), let used = Double(match.used), let total = Double(match.total), total > 0 {
            var resets: Date?
            if let day = text.firstMatch(of: /\d{4}-\d{2}-\d{2}|\d{1,2}\/\d{1,2}\/\d{4}/) { resets = parseDay(String(day.output)) }
            result.windows = [LimitWindow(id: "credits", label: String(localized: "Credits"), usedPercent: min(100, used / total * 100), resetsAt: resets)]
            result.credits = "\(match.used) of \(match.total)"
        } else {
            result.rawText = text
        }
    }

    /// The text after "key:" on the first line starting with (or containing) one of `keys`, case-insensitive.
    static func value(of keys: [String], in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let lower = line.lowercased()
            for key in keys where lower.contains(key) {
                if let colon = line.firstIndex(of: ":") {
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { return value }
                }
            }
        }
        return nil
    }

    static func parseDay(_ text: String) -> Date? {
        for format in ["yyyy-MM-dd", "MM/dd/yyyy", "MMM d, yyyy", "MMMM d, yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) { return date }
        }
        return nil
    }
}
