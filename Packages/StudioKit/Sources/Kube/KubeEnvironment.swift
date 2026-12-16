import Foundation

/// What a cluster is for, read only from an unambiguous whole word in its context or cluster name — never guessed:
/// "prod-eu" is production, "preprod" and "pre-prod" are not, "prod-test" says two things and so nothing.
public enum KubeEnvironment: String, Sendable, CaseIterable {
    case production
    case preproduction
    case test

    /// The environment the names agree on; nil when none says one or they disagree.
    public static func classify(_ names: [String]) -> KubeEnvironment? {
        let found = Set(names.compactMap(classify))
        return found.count == 1 ? found.first : nil
    }

    /// The environment one name says, by whole words split at anything but letters and digits.
    public static func classify(_ name: String) -> KubeEnvironment? {
        let words = name.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        var found = Set<KubeEnvironment>()
        for (index, word) in words.enumerated() {
            let previous = index > 0 ? words[index - 1] : nil
            switch word {
            case "prod", "production":
                if previous == "pre" { found.insert(.preproduction) }
                else if previous == "non" { continue }
                else { found.insert(.production) }
            case "preprod", "preproduction", "staging", "stage": found.insert(.preproduction)
            case "test", "dev": found.insert(.test)
            default: continue
            }
        }
        return found.count == 1 ? found.first : nil
    }
}

extension KubeContext {
    /// What the context's name and cluster say it is, if they say it plainly.
    public var environment: KubeEnvironment? { KubeEnvironment.classify([name, cluster]) }
}
