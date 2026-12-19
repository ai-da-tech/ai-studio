import Foundation

/// Cache writes and cache hits are already part of input. Only hits are optional in the task report.
public struct TokenBreakdown: Sendable {
    public private(set) var fresh = 0
    public private(set) var written = 0
    public private(set) var cached = 0
    public private(set) var generated = 0
    public private(set) var estimated = 0
    private var estimatedCached = 0

    public init(_ records: [UsageRecord]) {
        for record in records {
            fresh += record.inputTokens - record.cachedTokens - record.cacheWriteTokens
            written += record.cacheWriteTokens
            cached += record.cachedTokens
            generated += record.outputTokens
            if record.estimated {
                estimated += record.inputTokens + record.outputTokens
                estimatedCached += record.cachedTokens
            }
        }
    }

    public func total(includingCache: Bool) -> Int {
        fresh + written + generated + (includingCache ? cached : 0)
    }

    public func guessed(includingCache: Bool) -> Int {
        estimated - (includingCache ? 0 : estimatedCached)
    }
}
