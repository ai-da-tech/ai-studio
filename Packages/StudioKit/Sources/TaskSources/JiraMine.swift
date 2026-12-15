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

    /// Jira's own fields (`accountId`, `key`, `emailAddress`) or atlassian-mcp's (`account_id`, `key`, `email`).
    init?(_ user: [String: Any]) {
        accountID = (user["accountId"] ?? user["account_id"]) as? String
        key = user["key"] as? String
        email = (user["emailAddress"] ?? user["email"]) as? String
        if accountID == nil, key == nil, email == nil { return nil }
    }

    func same(as other: JiraPerson) -> Bool {
        if let a = accountID, let b = other.accountID { return a == b }
        if let a = key, let b = other.key { return a == b }
        if let a = email, let b = other.email { return a.caseInsensitiveCompare(b) == .orderedSame }
        return false
    }
}
