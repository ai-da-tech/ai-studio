import Foundation
import GRDB

public struct TokenRates: Codable, Equatable, Sendable {
    public var input: Decimal = 0
    public var output: Decimal = 0
    public var read: Decimal = 0
    public var write: Decimal = 0
    public init() {}

    public var valid: Bool {
        [input, output, read, write].allSatisfy { !$0.isNaN && $0 >= 0 && $0 <= 1_000_000_000 }
    }
}

public struct UsageCost: Identifiable, Sendable {
    public let project: UUID
    public let provider: String
    public let model: String
    public let estimated: Bool
    public let input, output, read, write: Int
    public var key: String { "\(provider.utf8.count):" + provider + model }
    public var id: String { project.uuidString + key }

    public func amount(at rates: TokenRates) -> Decimal? {
        guard rates.valid else { return nil }
        let fresh = Decimal(input) * rates.input + Decimal(output) * rates.output
        let cached = Decimal(read) * rates.read + Decimal(write) * rates.write
        return (fresh + cached) / 1_000_000
    }
}

extension UsageStore {
    public func costs(projects: [UUID], since: Date) throws -> [UsageCost] {
        guard !projects.isEmpty else { return [] }
        return try writer.read { db in
            let rows = try Row.fetchAll(db, UsageRecord.filter(projects.contains(Column("projectID")) && Column("at") >= since)
                .select(sql: """
                projectID, provider, model, MAX(estimated) AS guessed,
                SUM(MAX(0, inputTokens - cachedTokens - cacheWriteTokens)) AS fresh,
                SUM(outputTokens) AS generated, SUM(cachedTokens) AS hits, SUM(cacheWriteTokens) AS writes
                """)
                .group(Column("projectID"), Column("provider"), Column("model"))
                .order(Column("provider"), Column("model")))
            return rows.map { row in
                UsageCost(project: row["projectID"], provider: row["provider"], model: row["model"],
                          estimated: row["guessed"], input: row["fresh"], output: row["generated"],
                          read: row["hits"], write: row["writes"])
            }
        }
    }
}
