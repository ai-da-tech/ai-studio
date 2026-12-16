import Foundation
import Synchronization

/// Who the Jira account a source reads with is, looked up once per sync: its issues say whether they are the
/// user's own by it. nil when Jira wouldn't say, and then issues don't say either.
final class JiraMe: Sendable {
    private let found = Mutex<JiraPerson??>(nil)

    init() {}

    /// Who the account is, `look` asked the first time only.
    func person(_ look: @Sendable () async throws -> JiraPerson) async -> JiraPerson? {
        if let known = found.withLock({ $0 }) { return known }
        let person = try? await look()
        found.withLock { $0 = .some(person) }
        return person
    }

    /// Whether `assignee` — Jira's user object or atlassian-mcp's simplified one; nil or none for nobody — is me.
    func isMine(_ assignee: Any?, look: @Sendable () async throws -> JiraPerson) async -> Bool? {
        guard let me = await person(look) else { return nil }
        guard let user = assignee as? [String: Any], let them = JiraPerson(user) else { return false }
        return them.same(as: me)
    }
}

/// A Jira user by what identifies them: the account id on Jira Cloud, the key or name on Server and Data Center.
struct JiraPerson: Sendable, Equatable {
    var accountID: String?
    var key: String?
    var email: String?
    /// The name shown, which tells a person by when nothing else is given.
    var name: String?

    /// Jira's own fields (`accountId`, `key`, `emailAddress`, `displayName`) or atlassian-mcp's (`account_id`, `key`,
    /// `email`, `display_name`).
    init?(_ user: [String: Any]) {
        accountID = (user["accountId"] ?? user["account_id"]) as? String
        key = user["key"] as? String
        email = (user["emailAddress"] ?? user["email"]) as? String
        name = (user["displayName"] ?? user["display_name"]) as? String
        if accountID == nil, key == nil, email == nil, name == nil { return nil }
    }

    /// The account id on Jira Cloud, the key on Server and Data Center; the email where atlassian-mcp gives
    /// neither (its users on Cloud).
    var id: String? { accountID ?? key ?? email?.lowercased() }

    func same(as other: JiraPerson) -> Bool {
        if let a = accountID, let b = other.accountID { return a == b }
        if let a = key, let b = other.key { return a == b }
        if let a = email, let b = other.email { return a.caseInsensitiveCompare(b) == .orderedSame }
        if accountID == nil, key == nil, email == nil, other.accountID == nil, other.key == nil, other.email == nil,
           let a = name, let b = other.name { return a == b }
        return false
    }
}
