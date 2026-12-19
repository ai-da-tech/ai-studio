import AppKit
import Observation
import RabbitMQ
import StudioArt
import SwiftUI

/// One RabbitMQ of the project, reached through its management API with its MCP server's user: what the broker
/// says about itself, its queues and exchanges, read again every few seconds while shown.
@MainActor
@Observable
final class RabbitBrowser {
    enum State { case connecting, connected, failed(String) }

    let entry: ProjectMCP.QueueConnection
    let client: RabbitClient
    private(set) var state = State.connecting
    private(set) var overview: RabbitOverview?
    private(set) var queues: [RabbitQueue] = []
    private(set) var exchanges: [RabbitExchange] = []
    private(set) var readAt: Date?
    var filter = ""
    var pickedQueue: RabbitQueue.ID?
    var pickedExchange: RabbitExchange.ID?
    /// Bindings of what is picked, messages peeked from the picked queue.
    private(set) var bindings: [RabbitBinding] = []
    private(set) var messages: [RabbitMessage]?
    private(set) var peeking = false
    var problem: String?
    var notice: String?

    init(_ entry: ProjectMCP.QueueConnection) {
        self.entry = entry
        client = RabbitClient(entry.connection)
    }

    var name: String { entry.name }
    var readOnly: Bool { entry.readOnly }

    func connect() async {
        if overview == nil { state = .connecting }
        do {
            overview = try await client.overview()
            state = .connected
            await read()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Queues and exchanges again; what is picked stays picked.
    func read() async {
        do {
            async let queues = client.queues()
            async let exchanges = client.exchanges()
            self.queues = try await queues
            self.exchanges = try await exchanges
            overview = try? await client.overview()
            readAt = .now
            if case .failed = state { state = .connected }
        } catch {
            if queues.isEmpty { state = .failed(error.localizedDescription) }
        }
    }

    /// Reads every five seconds while the page is shown.
    func watch() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, case .connected = state else { continue }
            await read()
        }
    }

    func matches(_ name: String, _ vhost: String) -> Bool {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty || name.localizedCaseInsensitiveContains(filter) || vhost.localizedCaseInsensitiveContains(filter)
    }

    var shownQueues: [RabbitQueue] { queues.filter { matches($0.name, $0.vhost) } }
    var shownExchanges: [RabbitExchange] { exchanges.filter { matches($0.name, $0.vhost) } }
    var queue: RabbitQueue? { queues.first { $0.id == pickedQueue } }
    var exchange: RabbitExchange? { exchanges.first { $0.id == pickedExchange } }
    /// Vhosts seen, for the publish sheet.
    var vhosts: [String] { Array(Set(exchanges.map(\.vhost) + queues.map(\.vhost))).sorted() }

    func showBindings() async {
        bindings = []
        messages = nil
        do {
            if let queue {
                bindings = try await client.bindings(ofQueue: queue.name, vhost: queue.vhost)
            } else if let exchange {
                bindings = try await client.bindings(fromExchange: exchange.name, vhost: exchange.vhost)
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    func peek(_ count: Int) async {
        guard let queue else { return }
        peeking = true
        defer { peeking = false }
        do {
            messages = try await client.peek(queue: queue.name, vhost: queue.vhost, count: count)
            await read()
        } catch {
            problem = error.localizedDescription
        }
    }

    func purge(_ queue: RabbitQueue) async {
        do {
            try await client.purge(queue: queue.name, vhost: queue.vhost)
            messages = nil
            await read()
        } catch {
            problem = error.localizedDescription
        }
    }

    func publish(_ draft: RabbitDraft) async -> Bool {
        do {
            let routed = try await client.publish(
                exchange: draft.exchange, vhost: draft.vhost, routingKey: draft.routingKey, payload: draft.payload,
                contentType: draft.contentType, headers: draft.headerValues
            )
            notice = routed ? String(localized: "Published.") : String(localized: "Published, but no queue is bound to take it: the message is gone.")
            await read()
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}

/// A message to publish, as the sheet edits it.
struct RabbitDraft {
    var vhost = "/"
    var exchange = ""
    var routingKey = ""
    var contentType = "application/json"
    var headers = ""
    var payload = ""

    /// `name: value` lines.
    var headerValues: [String: String] {
        headers.split(whereSeparator: \.isNewline).reduce(into: [:]) { values, line in
            guard let colon = line.firstIndex(of: ":") else { return }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { values[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
    }
}

/// A RabbitMQ in the sidebar: its queues and its exchanges.
struct RabbitSidebarSection: View {
    let browser: RabbitBrowser
    /// Whether what is under its header shows; folded with the chevron before its name, as a Mongo connection is.
    private var expanded: Binding<Bool> { NavigatorFolding.shared.binding("db", browser.name) }

    var body: some View {
        DisclosureGroup(isExpanded: expanded) {
            switch browser.state {
            case .connecting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
            case .failed:
                EmptyView()
            case .connected:
                Label {
                    HStack {
                        Text("Queues")
                        Spacer()
                        Text(verbatim: "\(browser.queues.count)").foregroundStyle(.tertiary).monospacedDigit()
                    }
                } icon: { Image(systemName: "tray.2") }
                    .tag(DatabaseItem.rabbit(connection: browser.name, part: .queues))
                Label {
                    HStack {
                        Text("Exchanges")
                        Spacer()
                        Text(verbatim: "\(browser.exchanges.count)").foregroundStyle(.tertiary).monospacedDigit()
                    }
                } icon: { Image(systemName: "arrow.triangle.branch") }
                    .tag(DatabaseItem.rabbit(connection: browser.name, part: .exchanges))
            }
        } label: {
            ConnectionHeader(icon: "tray.2", name: browser.name, details: ["RabbitMQ", browser.entry.connection.place],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(), isExpanded: expanded) {
                Task { await browser.connect() }
            }
            .foldsWithTree(expanded)
        }
    }
}

/// A RabbitMQ's queues or exchanges: the table, and what's picked on the right.
struct RabbitPage: View {
    @Bindable var browser: RabbitBrowser
    let part: DatabaseItem.RabbitPart
    @State private var queueOrder = [KeyPathComparator(\RabbitQueue.name)]
    @State private var exchangeOrder = [KeyPathComparator(\RabbitExchange.name)]
    @State private var publishing: RabbitDraft?
    @State private var purging: RabbitQueue?

    var body: some View {
        VStack(spacing: 0) {
            if case .failed = browser.state {} else {
                bar
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if case .failed(let message) = browser.state {
                ConnectionUnreachable(name: browser.name, message: message) { Task { await browser.connect() } }
            } else {
                RememberedSplit(storageKey: "RabbitDetailsShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: !(part == .queues && browser.queue != nil || part == .exchanges && browser.exchange != nil)) {
                    VStack(spacing: 0) {
                        if part == .queues { queueTable } else { exchangeTable }
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if part == .queues, let queue = browser.queue {
                        RabbitQueueView(browser: browser, queue: queue, publish: { publishing = draft(to: "", key: queue.name, vhost: queue.vhost) }, purge: { purging = queue })
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if part == .exchanges, let exchange = browser.exchange {
                        RabbitExchangeView(browser: browser, exchange: exchange, publish: { publishing = draft(to: exchange.name, key: "", vhost: exchange.vhost) })
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task { await browser.watch() }
        .task(id: [browser.pickedQueue ?? "", browser.pickedExchange ?? "", part == .queues ? "q" : "e"]) { await browser.showBindings() }
        .alert("It didn't work", isPresented: Binding(get: { browser.problem != nil }, set: { if !$0 { browser.problem = nil } })) {
            Button("OK") { browser.problem = nil }
        } message: {
            Text(verbatim: browser.problem ?? "")
        }
        .confirmationDialog(
            Text("Purge “\(purging?.name ?? "")”?"),
            isPresented: Binding(get: { purging != nil }, set: { if !$0 { purging = nil } })
        ) {
            Button("Purge", role: .destructive) {
                if let queue = purging { Task { await browser.purge(queue) } }
                purging = nil
            }
        } message: {
            Text("Its \(purging?.ready ?? 0) ready messages are dropped and can't be brought back. Messages taken by consumers and not yet acknowledged stay.")
        }
        .sheet(isPresented: Binding(get: { publishing != nil }, set: { if !$0 { publishing = nil } })) {
            RabbitPublishSheet(browser: browser, draft: publishing ?? RabbitDraft()) { publishing = nil }
        }
    }

    private func draft(to exchange: String, key: String, vhost: String) -> RabbitDraft {
        var draft = RabbitDraft()
        draft.exchange = exchange
        draft.routingKey = key
        draft.vhost = vhost
        return draft
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if let overview = browser.overview {
                Text(verbatim: [overview.cluster, "RabbitMQ \(overview.version)"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(overview.ready) ready · \(overview.unacked) unacked · \(overview.connections) connections")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer()
            if let notice = browser.notice {
                Text(verbatim: notice).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(4))
                        browser.notice = nil
                    }
            }
            TextField("Filter", text: $browser.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            Button { Task { await browser.read() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if browser.readOnly {
                ReadOnlyBadge(help: "The project's RabbitMQ server isn't allowed changes, so this page doesn't publish or purge either.")
            } else {
                Button { publishing = draft(to: browser.exchange?.name ?? "", key: browser.queue?.name ?? "", vhost: browser.queue?.vhost ?? browser.exchange?.vhost ?? "/") } label: {
                    Image(systemName: "paperplane")
                }
                .help("Publish a Message…")
                .accessibilityLabel("Publish a Message…")
            }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var queueTable: some View {
        Table(browser.shownQueues.sorted(using: queueOrder), selection: $browser.pickedQueue, sortOrder: $queueOrder) {
            TableColumn("Name", value: \.name) { queue in
                Text(verbatim: queue.name).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 120, ideal: 180)
            TableColumn("Vhost", value: \.vhost) { queue in Text(verbatim: queue.vhost).foregroundStyle(.secondary) }
                .width(min: 30, ideal: 40)
            TableColumn("Type", value: \.type) { queue in Text(verbatim: queue.type).foregroundStyle(.secondary) }
                .width(min: 44, ideal: 56)
            TableColumn("Ready", value: \.ready) { queue in number(queue.ready) }
                .width(min: 44, ideal: 56)
            TableColumn("Unacked", value: \.unacked) { queue in number(queue.unacked) }
                .width(min: 44, ideal: 56)
            TableColumn("Consumers", value: \.consumers) { queue in
                Text(verbatim: "\(queue.consumers)")
                    .monospacedDigit()
                    .foregroundStyle(queue.consumers == 0 && queue.ready > 0 ? StudioColor.failure : .secondary)
            }
            .width(min: 44, ideal: 56)
            TableColumn("In/s", value: \.publishRate) { queue in rate(queue.publishRate) }
                .width(min: 36, ideal: 44)
            TableColumn("Out/s", value: \.deliverRate) { queue in rate(queue.deliverRate) }
                .width(min: 36, ideal: 44)
        }
        .contextMenu(forSelectionType: RabbitQueue.ID.self) { ids in
            if let queue = browser.queues.first(where: { ids.contains($0.id) }) {
                Button("Copy Name") { copy(queue.name) }
                if !browser.readOnly {
                    Button("Publish to This Queue…") { publishing = draft(to: "", key: queue.name, vhost: queue.vhost) }
                    Divider()
                    Button("Purge…", role: .destructive) { purging = queue }
                }
            }
        }
        .overlay {
            if browser.queues.isEmpty, case .connected = browser.state { note("No queues.") }
        }
    }

    private var exchangeTable: some View {
        Table(browser.shownExchanges.sorted(using: exchangeOrder), selection: $browser.pickedExchange, sortOrder: $exchangeOrder) {
            TableColumn("Name", value: \.name) { exchange in
                if exchange.name.isEmpty {
                    Text("(default)").foregroundStyle(.secondary)
                } else {
                    Text(verbatim: exchange.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 120, ideal: 180)
            TableColumn("Vhost", value: \.vhost) { exchange in Text(verbatim: exchange.vhost).foregroundStyle(.secondary) }
                .width(min: 30, ideal: 40)
            TableColumn("Type", value: \.type) { exchange in Text(verbatim: exchange.type).foregroundStyle(.secondary) }
                .width(min: 44, ideal: 56)
            TableColumn("In/s", value: \.inRate) { exchange in rate(exchange.inRate) }
                .width(min: 36, ideal: 44)
            TableColumn("Out/s", value: \.outRate) { exchange in rate(exchange.outRate) }
                .width(min: 36, ideal: 44)
        }
        .contextMenu(forSelectionType: RabbitExchange.ID.self) { ids in
            if let exchange = browser.exchanges.first(where: { ids.contains($0.id) }) {
                Button("Copy Name") { copy(exchange.name) }
                if !browser.readOnly, !exchange.internal {
                    Button("Publish to This Exchange…") { publishing = draft(to: exchange.name, key: "", vhost: exchange.vhost) }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if part == .queues {
                Text("\(browser.shownQueues.count) of \(browser.queues.count) queues")
            } else {
                Text("\(browser.shownExchanges.count) of \(browser.exchanges.count) exchanges")
            }
            Spacer()
            if let readAt = browser.readAt {
                Text("Read at \(readAt.formatted(date: .omitted, time: .standard)), again every 5 seconds")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
    }

    private func number(_ value: Int) -> some View {
        Text(verbatim: value.formatted())
            .monospacedDigit()
            .foregroundStyle(value == 0 ? .tertiary : .primary)
    }

    private func rate(_ value: Double) -> some View {
        Text(verbatim: value == 0 ? "—" : value.formatted(.number.precision(.fractionLength(0...1))))
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The picked queue: its settings, what it's bound to, and messages peeked from its head.
private struct RabbitQueueView: View {
    let browser: RabbitBrowser
    let queue: RabbitQueue
    let publish: () -> Void
    let purge: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: queue.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !browser.readOnly {
                    Button(action: publish) { Image(systemName: "paperplane") }
                        .help("Publish to This Queue…")
                        .accessibilityLabel("Publish to This Queue…")
                    Button(action: purge) { Image(systemName: "trash") }
                        .help("Purge…")
                        .accessibilityLabel("Purge…")
                        .disabled(queue.ready == 0)
                }
                Button { browser.pickedQueue = nil } label: { Image(systemName: "xmark") }
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            .buttonStyle(.borderless)
            .padding(8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                        RabbitRow("Type", queue.type)
                        RabbitRow("State", queue.state)
                        RabbitRow("Messages", "\(queue.messages) — \(queue.ready) ready, \(queue.unacked) unacked")
                        RabbitRow("Consumers", "\(queue.consumers)")
                        RabbitRow("Features", [queue.durable ? "durable" : "transient", queue.autoDelete ? "auto-delete" : "", queue.exclusive ? "exclusive" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
                        RabbitRow("Node", queue.node)
                        ForEach(queue.arguments.keys.sorted(), id: \.self) { key in
                            GridRow {
                                Text(verbatim: key).foregroundStyle(.secondary)
                                Text(verbatim: queue.arguments[key] ?? "").textSelection(.enabled)
                            }
                        }
                    }
                    .font(.caption)
                    RabbitBindingList(bindings: browser.bindings, from: false)
                    messages
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Messages").font(.subheadline.weight(.semibold))
                Spacer()
                if browser.peeking { ProgressView().controlSize(.mini) }
                Menu("Peek") {
                    ForEach([1, 10, 50], id: \.self) { count in
                        Button("First \(count)") { Task { await browser.peek(count) } }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(queue.ready == 0 || browser.peeking)
                .help("Takes messages from the head of the queue and puts them right back: they stay, marked redelivered.")
            }
            if let messages = browser.messages {
                if messages.isEmpty {
                    note("The queue had no ready messages.")
                }
                ForEach(messages) { message in
                    RabbitMessageView(message: message)
                }
            }
        }
    }
}

/// The picked exchange: its settings and where it sends.
private struct RabbitExchangeView: View {
    let browser: RabbitBrowser
    let exchange: RabbitExchange
    let publish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if exchange.name.isEmpty {
                    Text("(default)").font(.headline)
                } else {
                    Text(verbatim: exchange.name).font(.headline).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !browser.readOnly, !exchange.internal {
                    Button(action: publish) { Image(systemName: "paperplane") }
                        .help("Publish to This Exchange…")
                        .accessibilityLabel("Publish to This Exchange…")
                }
                Button { browser.pickedExchange = nil } label: { Image(systemName: "xmark") }
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            .buttonStyle(.borderless)
            .padding(8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                        RabbitRow("Type", exchange.type)
                        RabbitRow("Vhost", exchange.vhost)
                        RabbitRow("Features", [exchange.durable ? "durable" : "transient", exchange.autoDelete ? "auto-delete" : "", exchange.internal ? "internal" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
                        ForEach(exchange.arguments.keys.sorted(), id: \.self) { key in
                            GridRow {
                                Text(verbatim: key).foregroundStyle(.secondary)
                                Text(verbatim: exchange.arguments[key] ?? "").textSelection(.enabled)
                            }
                        }
                    }
                    .font(.caption)
                    if exchange.name.isEmpty {
                        note("The default exchange sends a message to the queue named by its routing key.")
                    } else {
                        RabbitBindingList(bindings: browser.bindings, from: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }
}

private struct RabbitRow: View {
    let label: LocalizedStringKey
    let value: String

    init(_ label: LocalizedStringKey, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        if !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary)
                Text(verbatim: value).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            }
        }
    }
}

/// Bindings: from a queue's side, the exchanges and keys it takes; from an exchange's, where it sends.
private struct RabbitBindingList: View {
    let bindings: [RabbitBinding]
    let from: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Bindings").font(.subheadline.weight(.semibold))
            if bindings.isEmpty {
                note(from ? "Bound to nothing: messages published here go nowhere." : "No bindings.")
            }
            ForEach(bindings) { binding in
                HStack(spacing: 6) {
                    Image(systemName: from ? (binding.destinationType == "exchange" ? "arrow.triangle.branch" : "tray") : "arrow.right")
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    if from {
                        Text(verbatim: binding.destination)
                    } else if binding.source.isEmpty {
                        Text("(default)").foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: binding.source)
                    }
                    if !binding.routingKey.isEmpty {
                        Text(verbatim: binding.routingKey)
                            .font(.code(-1))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            }
        }
    }
}

/// A peeked message: where it came from, its properties, and its payload, pretty when it's JSON.
private struct RabbitMessageView: View {
    let message: RabbitMessage
    @State private var showsProperties = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(message.id + 1)").foregroundStyle(.tertiary).monospacedDigit()
                Text(verbatim: message.exchange.isEmpty ? message.routingKey : "\(message.exchange) → \(message.routingKey)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(message.payloadBytes), countStyle: .memory))
                    .foregroundStyle(.secondary)
                if message.redelivered {
                    Image(systemName: "arrow.uturn.backward")
                        .foregroundStyle(.secondary)
                        .help("Redelivered: it was taken before and put back")
                }
                if !message.properties.isEmpty {
                    Button { showsProperties.toggle() } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help("Properties")
                        .accessibilityLabel("Properties")
                }
            }
            .font(.caption)
            if showsProperties {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    ForEach(message.properties.keys.sorted(), id: \.self) { key in
                        GridRow {
                            Text(verbatim: key).foregroundStyle(.secondary)
                            Text(verbatim: message.properties[key] ?? "").textSelection(.enabled)
                        }
                    }
                }
                .font(.caption)
            }
            Text(verbatim: shown)
                .font(.code(-1))
                .textSelection(.enabled)
                .lineLimit(40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private var shown: String {
        if let json = try? JSONSerialization.jsonObject(with: message.payload, options: [.fragmentsAllowed]),
           JSONSerialization.isValidJSONObject(json),
           let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: pretty, as: UTF8.self)
        }
        if let text = S3BucketState.text(message.payload) {
            return message.payload.count < message.payloadBytes ? text + "\n…" : text
        }
        return String(localized: "\(message.payloadBytes) bytes, not text")
    }
}

/// Where a message goes and what it says.
private struct RabbitPublishSheet: View {
    let browser: RabbitBrowser
    @State var draft: RabbitDraft
    let done: () -> Void
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Publish a Message").font(.headline)
            Form {
                if browser.vhosts.count > 1 {
                    Picker("Vhost", selection: $draft.vhost) {
                        ForEach(browser.vhosts, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                }
                Picker("Exchange", selection: $draft.exchange) {
                    ForEach(browser.exchanges.filter { $0.vhost == draft.vhost && !$0.internal }) { exchange in
                        Text(verbatim: exchange.name.isEmpty ? String(localized: "(default)") : exchange.name).tag(exchange.name)
                    }
                }
                TextField("Routing key", text: $draft.routingKey, prompt: draft.exchange.isEmpty ? Text("the queue's name") : nil)
                TextField("Content type", text: $draft.contentType)
                TextField("Headers", text: $draft.headers, prompt: Text("name: value, a line each"), axis: .vertical)
                    .lineLimit(1...4)
            }
            .formStyle(.columns)
            Text("Payload").font(.subheadline)
            TextEditor(text: $draft.payload)
                .font(.code())
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(StudioColor.hairline))
            HStack {
                Text("Sent as a persistent message.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel, action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Publish") {
                    sending = true
                    Task {
                        let sent = await browser.publish(draft)
                        sending = false
                        if sent { done() }
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(sending)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
