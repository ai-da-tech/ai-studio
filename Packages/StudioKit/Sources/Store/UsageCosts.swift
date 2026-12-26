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
    public var key: String { Self.rateKey(provider: provider, model: model) }
    static func rateKey(provider: String, model: String) -> String { "\(provider.utf8.count):" + provider + model }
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

public struct UsageLedger: Sendable {
    public let records: [UsageRecord]
    public let titles: [UUID: String]

    public init(records: [UsageRecord], titles: [UUID: String]) {
        self.records = records
        self.titles = titles
    }
}

extension UsageStore {
    public func ledger(projects: [UUID], since: Date) throws -> UsageLedger {
        try writer.read { db in
            let records = try UsageRecord.filter(projects.contains(Column("projectID")) && Column("at") >= since)
                .order(Column("at").desc, Column("id")).fetchAll(db)
            let titles = try Row.fetchAll(db, ProjectTask.filter(projects.contains(Column("projectID")))
                .select(Column("id"), Column("title")))
            return UsageLedger(records: records, titles: Dictionary(uniqueKeysWithValues: titles.map { ($0["id"], $0["title"]) }))
        }
    }
}

/// All four price components are disjoint. Missing tariffs never become a zero price.
public struct UsageBill: Sendable {
    public let counts: TokenBreakdown
    public private(set) var missing = 0
    public private(set) var fresh = Decimal.zero
    public private(set) var written = Decimal.zero
    public private(set) var cached = Decimal.zero
    public private(set) var generated = Decimal.zero
    public var subtotal: Decimal? { priced ? fresh + written + cached + generated : nil }
    private var priced = false

    public init(_ records: [UsageRecord], rates: [String: TokenRates]) {
        counts = TokenBreakdown(records)
        for (key, group) in Dictionary(grouping: records, by: \.rateKey) {
            guard let rate = rates[key], rate.valid else { missing += group.count; continue }
            priced = true
            let tokens = TokenBreakdown(group)
            fresh += Decimal(tokens.fresh) * rate.input / 1_000_000
            written += Decimal(tokens.written) * rate.write / 1_000_000
            cached += Decimal(tokens.cached) * rate.read / 1_000_000
            generated += Decimal(tokens.generated) * rate.output / 1_000_000
        }
    }
}

extension UsageRecord {
    public var rateKey: String { UsageCost.rateKey(provider: provider, model: model) }
}

public enum UsageRanking: Sendable {
    case tokens, cost, generated, fresh, cached

    public func value(_ bill: UsageBill) -> Decimal {
        switch self {
        case .tokens: Decimal(bill.counts.total(includingCache: true))
        case .cost: bill.subtotal ?? 0
        case .generated: Decimal(bill.counts.generated)
        case .fresh: Decimal(bill.counts.fresh)
        case .cached: Decimal(bill.counts.cached)
        }
    }
}
