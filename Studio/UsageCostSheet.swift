import Store
import SwiftUI

struct UsageCostSheet: View {
    let projects: [TaskWorkspace]
    @Environment(\.dismiss) private var dismiss
    @AppStorage("cost.usdPerMillion") private var stored = Data()
    @State private var rates: [String: TokenRates] = [:]
    @State private var days = 30
    @State private var rows: [UsageCost] = []
    @State private var editing: UsageCost?
    @State private var failure: String?
    @State private var periodStart = Date.now
    @State private var loading = true

    private func amount(_ row: UsageCost) -> Decimal? {
        rates[row.key].flatMap { row.amount(at: $0) }
    }

    private func money(_ value: Decimal) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(2...6)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Cost Center").font(.title2.bold())
                Spacer()
                Picker("Period", selection: $days) {
                    Text("This month").tag(0)
                    Text("Last 7 days").tag(7)
                    Text("Last 30 days").tag(30)
                    Text("Last 90 days").tag(90)
                }.fixedSize()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Estimate for open projects using current rates, including cache reads and writes.").foregroundStyle(.secondary)
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            else if loading { ProgressView() }
            else if rows.isEmpty { Text("No usage recorded") }
            else {
                UsageAnalysisButton(source: .projects(projects, periodStart))
                let amounts = rows.compactMap(amount)
                if !amounts.isEmpty {
                    LabeledContent("Subtotal with known rates", value: money(amounts.reduce(0, +))).font(.headline)
                }
                if rows.count != amounts.count {
                    Text("Missing rates are excluded from subtotals.").foregroundStyle(.orange)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(projects, id: \.project.id) { workspace in
                            let items = rows.filter { $0.project == workspace.project.id }
                            if !items.isEmpty {
                                let priced = items.compactMap(amount)
                                Divider()
                                HStack {
                                    Text(verbatim: workspace.project.name).bold()
                                    Spacer()
                                    if !priced.isEmpty { Text(verbatim: money(priced.reduce(0, +))) }
                                }
                                ForEach(items) { item in
                                    HStack {
                                        Text(verbatim: item.provider + " · " + item.model)
                                        Spacer()
                                        if let price = amount(item) {
                                            Text(verbatim: (item.estimated ? "≈ " : "") + money(price))
                                        } else { Text("No rate").foregroundStyle(.secondary) }
                                        Button("Rates…") { editing = item }
                                    }
                                }
                            }
                        }
                    }.monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20).frame(minWidth: 520, idealWidth: 620, minHeight: 340, idealHeight: 490)
        .onAppear { rates = (try? JSONDecoder().decode([String: TokenRates].self, from: stored)) ?? [:] }
        .task(id: days) {
            loading = true
            failure = nil
            let calendar = Calendar.current
            let start = days == 0 ? calendar.dateInterval(of: .month, for: .now)?.start : calendar.date(byAdding: .day, value: -days, to: .now)
            let ids = projects.map(\.project.id)
            let usage = projects.first?.usage
            do {
                let result = try await Task.detached { try usage?.costs(projects: ids, since: start ?? .now) ?? [] }.value
                guard !Task.isCancelled else { return }
                periodStart = start ?? .now
                rows = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            loading = false
        }
        .sheet(item: $editing) { item in
            RateEditor(name: item.provider + " · " + item.model, initial: rates[item.key]) { value in
                rates[item.key] = value
                do { stored = try JSONEncoder().encode(rates) }
                catch { failure = error.localizedDescription }
            }
        }
    }
}

private struct RateEditor: View {
    let name: String
    let initial: TokenRates?
    let save: (TokenRates?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var fields = ["", "", "", ""]

    private var parsed: TokenRates? {
        let numbers = fields.compactMap { try? Decimal($0, format: .number, lenient: false) }
        guard numbers.count == 4 else { return nil }
        var result = TokenRates()
        result.input = numbers[0]
        result.output = numbers[1]
        result.read = numbers[2]
        result.write = numbers[3]
        return result.valid ? result : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: name).font(.headline)
            Text("USD per million tokens across all projects")
            Form {
                TextField("Fresh input", text: $fields[0])
                TextField("Output", text: $fields[1])
                TextField("Cache reads", text: $fields[2])
                TextField("Cache writes", text: $fields[3])
            }
            HStack {
                if initial != nil { Button("Remove") { save(nil); dismiss() } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { if let parsed { save(parsed); dismiss() } }
                    .disabled(parsed == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 400)
        .onAppear {
            if let initial {
                fields = [initial.input, initial.output, initial.read, initial.write].map {
                    $0.formatted(.number.grouping(.never).precision(.fractionLength(0...16)))
                }
            }
        }
    }
}
