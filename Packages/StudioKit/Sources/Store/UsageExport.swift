import Foundation

/// Only the selected ledger records. Never include conversation text or tool arguments.
public enum UsageExport: Sendable {
    case csv, json

    private struct Entry: Encodable {
        let record: UsageRecord
        let freshTokens: Int
        let usd: Decimal?
    }

    public func data(_ records: [UsageRecord], rates: [String: TokenRates]) throws -> Data {
        let entries = records.map { record in
            let bill = UsageBill([record], rates: rates)
            return Entry(record: record, freshTokens: bill.counts.fresh, usd: bill.subtotal)
        }
        if self == .json {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            return try encoder.encode(entries)
        }
        func cell(_ text: String) -> String {
            let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first
            let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var csv = "at,id,project,task,chat,agent,provider,model,fresh,cache_read,cache_write,generated,estimated,usd\r\n"
        for entry in entries {
            let row = entry.record
            let fields = [row.at.ISO8601Format(), row.id.uuidString, row.projectID?.uuidString ?? "",
                          row.taskID?.uuidString ?? "", row.chatID?.uuidString ?? "",
                          cell(row.agentID), cell(row.provider), cell(row.model), String(entry.freshTokens),
                          String(row.cachedTokens), String(row.cacheWriteTokens), String(row.outputTokens),
                          String(row.estimated), entry.usd.map { NSDecimalNumber(decimal: $0).stringValue } ?? ""]
            csv += fields.joined(separator: ",") + "\r\n"
        }
        return Data(csv.utf8)
    }
}
