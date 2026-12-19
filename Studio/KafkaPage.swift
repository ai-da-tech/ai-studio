import AppKit
import Kafka
import Observation
import StudioArt
import SwiftUI

/// One Kafka cluster of the project, reached through its own protocol with its MCP server's brokers and key: the
/// cluster's topics with what they hold, its consumer groups, and the topic or group open.
@MainActor
@Observable
final class KafkaBrowser {
    enum State { case connecting, connected, failed(String) }

    let entry: ProjectMCP.StreamConnection
    let client: KafkaClient
    private(set) var state = State.connecting
    private(set) var cluster: KafkaCluster?
    private(set) var held: [String: [Int32: KafkaOffsets]] = [:]
    private(set) var groups: [KafkaGroupSummary] = []
    private(set) var readAt: Date?
    var filter = ""
    var showsInternal = false
    var pickedTopic: KafkaTopic.ID?
    var pickedGroup: KafkaGroupSummary.ID?
    /// The topic open full size, by name.
    var openTopic: String?
    private var topicStates: [String: KafkaTopicState] = [:]
    private(set) var group: KafkaGroup?
    private(set) var groupHeld: [String: [Int32: KafkaOffsets]] = [:]
    private(set) var groupError: String?
    var problem: String?

    init(_ entry: ProjectMCP.StreamConnection) {
        self.entry = entry
        client = KafkaClient(entry.connection)
    }

    isolated deinit {
        let client = client
        Task { await client.close() }
    }

    var name: String { entry.name }

    func connect() async {
        if cluster == nil { state = .connecting }
        do {
            try await read()
            state = .connected
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Topics with their offsets, and the groups.
    func read() async throws {
        let cluster = try await client.cluster()
        self.cluster = cluster
        held = (try? await client.offsets(of: cluster.topics)) ?? held
        groups = (try? await client.groups()) ?? groups
        readAt = .now
    }

    func refresh() async {
        do {
            try await read()
            if case .failed = state { state = .connected }
        } catch {
            if cluster == nil { state = .failed(error.localizedDescription) } else { problem = error.localizedDescription }
        }
    }

    /// Reads again every 15 seconds while the page is shown.
    func watch() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, case .connected = state else { continue }
            try? await read()
        }
    }

    func reconnect() async {
        await client.close()
        topicStates = [:]
        openTopic = nil
        await connect()
    }

    var topics: [KafkaTopic] { (cluster?.topics ?? []).filter { showsInternal || !($0.isInternal || $0.name.hasPrefix("__")) } }

    var shownTopics: [KafkaTopic] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty ? topics : topics.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var shownGroups: [KafkaGroupSummary] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty ? groups : groups.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    func messages(in topic: String) -> Int64 { held[topic]?.values.reduce(0) { $0 + $1.count } ?? 0 }

    func topic(_ name: String) -> KafkaTopic? { cluster?.topics.first { $0.name == name } }

    func topicState(_ name: String) -> KafkaTopicState {
        if let state = topicStates[name] { return state }
        let state = KafkaTopicState(browser: self, name: name)
        topicStates[name] = state
        return state
    }

    func showGroup() async {
        group = nil
        groupError = nil
        guard let name = pickedGroup else { return }
        do {
            let found = try await client.group(name)
            let topics = (cluster?.topics ?? []).filter { found.committed[$0.name] != nil }
            groupHeld = (try? await client.offsets(of: topics)) ?? [:]
            if pickedGroup == name { group = found }
        } catch {
            if pickedGroup == name { groupError = error.localizedDescription }
        }
    }

    /// The group's lag on each partition it committed.
    var lags: [KafkaLag] {
        guard let group else { return [] }
        return group.committed.keys.sorted().flatMap { topic in
            (group.committed[topic] ?? [:]).keys.sorted().map { partition in
                let committed = group.committed[topic]?[partition] ?? 0
                let latest = groupHeld[topic]?[partition]?.latest
                return KafkaLag(topic: topic, partition: partition, committed: committed, latest: latest)
            }
        }
    }
}

struct KafkaLag: Identifiable, Hashable {
    var id: String { "\(topic):\(partition)" }
    let topic: String
    let partition: Int32
    let committed: Int64
    let latest: Int64?
    var lag: Int64? { latest.map { max($0 - committed, 0) } }
}

/// An open topic: which tab, where messages are read from, what was read and what's picked.
@MainActor
@Observable
final class KafkaTopicState {
    enum Tab: Hashable { case messages, partitions, configuration }
    enum From: String, CaseIterable, Identifiable {
        case newest, oldest, offset, time
        var id: String { rawValue }
    }

    let browser: KafkaBrowser
    let name: String
    var tab = Tab.messages
    var from = From.newest
    var offset = ""
    var time = Date.now.addingTimeInterval(-3600)
    var partition: Int32?
    var limit = 100
    var filter = ""
    private(set) var records: [KafkaRecord] = []
    /// Keys and values written with a schema registry's schema, read with it: by record and "key" or "value".
    private(set) var decoded: [String: KafkaSchemaText] = [:]
    private(set) var unread = 0
    private(set) var isReading = false
    private(set) var readOnce = false
    var picked: KafkaRecord.ID?
    private(set) var configuration: [KafkaConfigEntry]?
    var onlyOverrides = true
    var problem: String?

    init(browser: KafkaBrowser, name: String) {
        self.browser = browser
        self.name = name
    }

    var topic: KafkaTopic? { browser.topic(name) }

    var shown: [KafkaRecord] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        guard !filter.isEmpty else { return records }
        return records.filter { record in
            [record.key, record.value].contains { data in data.map { String(decoding: $0, as: UTF8.self).localizedCaseInsensitiveContains(filter) } ?? false }
                || ["key", "value"].contains { decoded[record.id + "|" + $0]?.full.localizedCaseInsensitiveContains(filter) ?? false }
        }
    }

    var record: KafkaRecord? { records.first { $0.id == picked } }

    func read() async {
        guard let topic else { return }
        let start: KafkaStart = switch from {
        case .newest: .newest
        case .oldest: .oldest
        case .offset: .offset(Int64(offset.trimmingCharacters(in: .whitespaces)) ?? 0)
        case .time: .time(time)
        }
        isReading = true
        defer { isReading = false }
        do {
            let read = try await browser.client.read(topic, partition: partition, from: start, limit: limit)
            records = read.records
            unread = read.unread
            readOnce = true
            if let picked, !records.contains(where: { $0.id == picked }) { self.picked = nil }
            await decodeWithSchemas()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func decodeWithSchemas() async {
        guard browser.entry.connection.registry != nil else { return }
        var found: [String: KafkaSchemaText] = [:]
        for record in records {
            for (part, data) in [("key", record.key), ("value", record.value)] {
                switch await browser.client.schemaDecoded(data) {
                case .success(let message)?:
                    found[record.id + "|" + part] = KafkaSchemaText(full: message.value.text(pretty: true), line: message.value.text(),
                                                                     schema: "\(message.kind) · \(message.schemaID)")
                case .failure(let failure)?:
                    found[record.id + "|" + part] = KafkaSchemaText(full: failure.message, line: failure.message, schema: "—")
                case nil:
                    break
                }
            }
        }
        decoded = found
    }

    /// How the record's key or value reads: with its schema when it has one.
    func line(_ record: KafkaRecord, _ part: String) -> String? {
        decoded[record.id + "|" + part].map { String($0.line.prefix(300)) } ?? (part == "key" ? record.key : record.value).map(KafkaText.line)
    }

    func full(_ record: KafkaRecord, _ part: String) -> String? {
        decoded[record.id + "|" + part]?.full ?? (part == "key" ? record.key : record.value).map(KafkaText.full)
    }

    func loadConfiguration() async {
        guard configuration == nil else { return }
        do {
            configuration = try await browser.client.configuration(of: name)
        } catch {
            problem = error.localizedDescription
        }
    }

    func produce(partition: Int32?, key: String, value: String, headers: [KafkaHeader]) async -> Bool {
        guard let topic else { return false }
        do {
            let written = try await browser.client.produce(
                topic, partition: partition, key: key.isEmpty ? nil : Data(key.utf8), value: Data(value.utf8), headers: headers
            )
            from = .offset
            offset = String(written.offset)
            self.partition = written.partition
            await read()
            picked = records.first { $0.partition == written.partition && $0.offset == written.offset }?.id
            await browser.refresh()
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}

/// A Kafka cluster in the sidebar: its topics and its consumer groups.
struct KafkaSidebarSection: View {
    let browser: KafkaBrowser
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
                row("Topics", browser.topics.count, icon: "list.bullet.rectangle", part: .topics)
                row("Consumer Groups", browser.groups.count, icon: "person.2", part: .groups)
            }
        } label: {
            ConnectionHeader(icon: "wave.3.right", name: browser.name, details: ["Kafka", browser.entry.connection.place],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(), isExpanded: expanded) {
                Task { await browser.reconnect() }
            }
            .foldsWithTree(expanded)
        }
        // The rows change from one to two when the cluster answers; a fresh section keeps the list from
        // drawing the old one beside the new (seen with the second row picked at once).
        .id(stateKey)
    }

    private var stateKey: String {
        switch browser.state {
        case .connecting: "connecting"
        case .connected: "connected"
        case .failed: "failed"
        }
    }

    private func row(_ title: LocalizedStringKey, _ count: Int, icon: String, part: DatabaseItem.KafkaPart) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: "\(count)").foregroundStyle(.tertiary).monospacedDigit()
            }
        } icon: { Image(systemName: icon) }
            .tag(DatabaseItem.kafka(connection: browser.name, part: part))
    }
}

/// A Kafka cluster's topics (or one topic, open) or its consumer groups.
struct KafkaPage: View {
    @Bindable var browser: KafkaBrowser
    let part: DatabaseItem.KafkaPart
    @State private var topicOrder = [KeyPathComparator(\KafkaTopic.name)]
    @State private var groupOrder = [KeyPathComparator(\KafkaGroupSummary.name)]
    @State private var producing: String?

    var body: some View {
        VStack(spacing: 0) {
            if part == .topics, let open = browser.openTopic, browser.topic(open) != nil {
                KafkaTopicPage(state: browser.topicState(open), produce: { producing = open })
            } else {
                if case .failed = browser.state {} else {
                    bar
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                }
                if case .failed(let message) = browser.state {
                    ConnectionUnreachable(name: browser.name, message: message) { Task { await browser.reconnect() } }
                } else if part == .topics {
                    VStack(spacing: 0) {
                        topicTable
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer(Text("\(browser.shownTopics.count) of \(browser.topics.count) topics"))
                    }
                } else {
                    RememberedSplit(storageKey: "KafkaGroupShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: browser.pickedGroup == nil) {
                        VStack(spacing: 0) {
                            groupTable
                            Rectangle().fill(StudioColor.hairline).frame(height: 1)
                            footer(Text("\(browser.shownGroups.count) of \(browser.groups.count) groups"))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } trailing: {
                        if browser.pickedGroup != nil {
                            KafkaGroupView(browser: browser)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Color.clear
                        }
                    }
                }
            }
        }
        .task { await browser.watch() }
        .task(id: browser.pickedGroup) { await browser.showGroup() }
        .alert("It didn't work", isPresented: Binding(get: { browser.problem != nil }, set: { if !$0 { browser.problem = nil } })) {
            Button("OK") { browser.problem = nil }
        } message: {
            Text(verbatim: browser.problem ?? "")
        }
        .sheet(isPresented: Binding(get: { producing != nil }, set: { if !$0 { producing = nil } })) {
            if let name = producing {
                KafkaProduceSheet(state: browser.topicState(name)) { produced in
                    producing = nil
                    if produced { browser.openTopic = name }
                }
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if let cluster = browser.cluster {
                Text("Brokers: \(cluster.brokers.count) · controller \(cluster.controller)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let id = cluster.id {
                    Text(verbatim: id).foregroundStyle(.tertiary).lineLimit(1).textSelection(.enabled)
                }
            }
            Spacer()
            if part == .topics {
                Toggle("Internal topics", isOn: $browser.showsInternal)
                    .toggleStyle(.checkbox)
                    .help("Topics Kafka keeps for itself, such as __consumer_offsets")
            }
            TextField("Filter", text: $browser.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            Button { Task { await browser.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if !browser.entry.allowsWrites { KafkaReadOnlyLabel() }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var topicTable: some View {
        Table(browser.shownTopics.sorted(using: topicOrder), selection: $browser.pickedTopic, sortOrder: $topicOrder) {
            TableColumn("Name", value: \.name) { topic in
                Text(verbatim: topic.name).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 160, ideal: 320)
            TableColumn("Partitions") { topic in number(Int64(topic.partitions.count)) }
                .width(min: 60, ideal: 70)
            TableColumn("Replication") { topic in number(Int64(topic.replication)) }
                .width(min: 60, ideal: 70)
            TableColumn("Messages") { topic in number(browser.messages(in: topic.name)) }
                .width(min: 70, ideal: 100)
            TableColumn("Under-replicated") { topic in
                Text(verbatim: topic.underReplicated == 0 ? "—" : "\(topic.underReplicated)")
                    .monospacedDigit()
                    .foregroundStyle(topic.underReplicated == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(StudioColor.failure))
            }
            .width(min: 60, ideal: 100)
        }
        .contextMenu(forSelectionType: KafkaTopic.ID.self) { names in
            if let name = names.first {
                Button("Open") { browser.openTopic = name }
                if browser.entry.allowsWrites { Button("Produce a Message…") { producing = name } }
                Button("Copy Name") { copy(name) }
            }
        } primaryAction: { names in
            if let name = names.first { browser.openTopic = name }
        }
        .overlay {
            if browser.topics.isEmpty, case .connected = browser.state { note("No topics.") }
        }
    }

    private var groupTable: some View {
        Table(browser.shownGroups.sorted(using: groupOrder), selection: $browser.pickedGroup, sortOrder: $groupOrder) {
            TableColumn("Name", value: \.name) { group in
                Text(verbatim: group.name).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 140, ideal: 260)
            TableColumn("Protocol", value: \.protocolType) { group in
                Text(verbatim: group.protocolType).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: KafkaGroupSummary.ID.self) { names in
            if let name = names.first { Button("Copy Name") { copy(name) } }
        }
        .overlay {
            if browser.groups.isEmpty, case .connected = browser.state { note("No consumer groups.") }
        }
    }

    private func footer(_ count: Text) -> some View {
        HStack {
            count
            Spacer()
            if let readAt = browser.readAt {
                Text("Read at \(readAt.formatted(date: .omitted, time: .standard)), again every 15 seconds")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
    }

    private func number(_ value: Int64) -> some View {
        Text(verbatim: value.formatted())
            .monospacedDigit()
            .foregroundStyle(value == 0 ? .tertiary : .primary)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A topic open: its messages read from a chosen point, its partitions, its configuration.
private struct KafkaTopicPage: View {
    @Bindable var state: KafkaTopicState
    let produce: () -> Void
    @State private var order = [KeyPathComparator(\KafkaConfigEntry.name)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { state.browser.openTopic = nil } label: {
                    Label("Topics", systemImage: "chevron.left")
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(verbatim: state.name).font(.callout.weight(.semibold)).lineLimit(1).textSelection(.enabled)
                Spacer()
                Picker("Tab", selection: $state.tab) {
                    Text("Messages").tag(KafkaTopicState.Tab.messages)
                    Text("Partitions").tag(KafkaTopicState.Tab.partitions)
                    Text("Configuration").tag(KafkaTopicState.Tab.configuration)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if state.browser.entry.allowsWrites {
                    Button(action: produce) { Image(systemName: "paperplane") }
                        .help("Produce a Message…")
                        .accessibilityLabel("Produce a Message…")
                } else {
                    KafkaReadOnlyLabel()
                }
            }
            .font(.callout)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch state.tab {
            case .messages: messages
            case .partitions: partitions
            case .configuration: configuration
            }
        }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
    }

    // MARK: Messages

    private var messages: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("From", selection: $state.from) {
                    Text("Newest").tag(KafkaTopicState.From.newest)
                    Text("Oldest").tag(KafkaTopicState.From.oldest)
                    Text("Offset").tag(KafkaTopicState.From.offset)
                    Text("Time").tag(KafkaTopicState.From.time)
                }
                .fixedSize()
                if state.from == .offset {
                    TextField("Offset", text: $state.offset, prompt: Text(verbatim: "0"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .onSubmit { Task { await state.read() } }
                } else if state.from == .time {
                    DatePicker("Time", selection: $state.time)
                        .labelsHidden()
                        .fixedSize()
                }
                Picker("Partition", selection: $state.partition) {
                    Text("All").tag(Int32?.none)
                    ForEach(state.topic?.partitions ?? []) { partition in
                        Text(verbatim: "\(partition.index)").tag(Int32?.some(partition.index))
                    }
                }
                .fixedSize()
                Picker("Limit", selection: $state.limit) {
                    ForEach([50, 100, 500, 1000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
                .fixedSize()
                Button("Read") { Task { await state.read() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glass)
                    .disabled(state.isReading)
                if state.isReading { ProgressView().controlSize(.mini) }
                Spacer()
                TextField("Search", text: $state.filter, prompt: Text("Key or value"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            RememberedSplit(storageKey: "KafkaRecordShare", minLeading: 360, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: state.record == nil) {
                VStack(spacing: 0) {
                    recordTable
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    HStack {
                        Text("\(state.shown.count) of \(state.records.count) messages")
                        if state.unread > 0 {
                            Text("· \(state.unread) in zstd batches not read: zstd isn't supported yet")
                                .foregroundStyle(StudioColor.failure)
                        }
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } trailing: {
                if let record = state.record {
                    KafkaRecordView(record: record, key: state.full(record, "key"), value: state.full(record, "value"),
                                    schema: state.decoded[record.id + "|value"]?.schema) { state.picked = nil }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
        }
        .task {
            if !state.readOnce { await state.read() }
        }
    }

    private var recordTable: some View {
        Table(state.shown, selection: $state.picked) {
            TableColumn("Partition") { record in
                Text(verbatim: "\(record.partition)").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 40, ideal: 55)
            TableColumn("Offset") { record in
                Text(verbatim: "\(record.offset)").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Time") { record in
                Text(verbatim: record.timestamp.formatted(date: .numeric, time: .standard)).foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 150)
            TableColumn("Key") { record in
                Text(verbatim: state.line(record, "key") ?? "—").lineLimit(1)
            }
            .width(min: 60, ideal: 120)
            TableColumn("Value") { record in
                Text(verbatim: state.line(record, "value") ?? "null")
                    .font(.code(-1))
                    .lineLimit(1)
            }
            .width(min: 160, ideal: 420)
        }
        .overlay {
            if state.records.isEmpty, state.readOnce, !state.isReading { note("No messages from there.") }
        }
    }

    // MARK: Partitions

    private var partitions: some View {
        let held = state.browser.held[state.name] ?? [:]
        return Table(state.topic?.partitions ?? []) {
            TableColumn("Partition") { partition in Text(verbatim: "\(partition.index)").monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Leader") { partition in
                Text(verbatim: partition.leader < 0 ? String(localized: "none") : "\(partition.leader)")
                    .foregroundStyle(partition.leader < 0 ? AnyShapeStyle(StudioColor.failure) : AnyShapeStyle(.primary))
            }
            .width(min: 50, ideal: 60)
            TableColumn("Replicas") { partition in
                Text(verbatim: partition.replicas.map(String.init).joined(separator: ", ")).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 90)
            TableColumn("In Sync") { partition in
                Text(verbatim: partition.inSync.map(String.init).joined(separator: ", "))
                    .foregroundStyle(partition.inSync.count < partition.replicas.count ? AnyShapeStyle(StudioColor.failure) : AnyShapeStyle(.secondary))
            }
            .width(min: 60, ideal: 90)
            TableColumn("Earliest") { partition in offset(held[partition.index]?.earliest) }
                .width(min: 60, ideal: 90)
            TableColumn("Latest") { partition in offset(held[partition.index]?.latest) }
                .width(min: 60, ideal: 90)
            TableColumn("Messages") { partition in offset(held[partition.index]?.count) }
                .width(min: 60, ideal: 90)
        }
    }

    private func offset(_ value: Int64?) -> some View {
        Text(verbatim: value.map { $0.formatted() } ?? "—").monospacedDigit()
    }

    // MARK: Configuration

    private var configuration: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Only what's set on the topic", isOn: $state.onlyOverrides)
                    .toggleStyle(.checkbox)
                Spacer()
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            let entries = (state.configuration ?? []).filter { !state.onlyOverrides || $0.isOverride }
            Table(entries.sorted(using: order), sortOrder: $order) {
                TableColumn("Name", value: \.name) { entry in
                    Text(verbatim: entry.name).fontWeight(entry.isOverride ? .semibold : .regular)
                }
                .width(min: 160, ideal: 280)
                TableColumn("Value") { entry in
                    Text(verbatim: entry.isSensitive ? "••••" : entry.value ?? "—")
                        .font(.code(-1))
                        .foregroundStyle(entry.isOverride ? .primary : .secondary)
                        .textSelection(.enabled)
                }
                .width(min: 120, ideal: 320)
            }
            .overlay {
                if state.configuration == nil {
                    ProgressView().controlSize(.small)
                } else if entries.isEmpty {
                    note("Nothing is set on this topic: it takes the broker's defaults.")
                }
            }
        }
        .task { await state.loadConfiguration() }
    }
}

/// A key or value read with its schema: laid out, on one line, and which schema.
struct KafkaSchemaText {
    let full: String
    let line: String
    let schema: String
}

/// How a key or value reads: text as it is, else hex.
enum KafkaText {
    static func text(_ data: Data) -> String? {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func line(_ data: Data) -> String {
        if let text = text(data) { return String(text.prefix(300)).replacingOccurrences(of: "\n", with: " ") }
        return data.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ") + (data.count > 32 ? " …" : "")
    }

    /// JSON laid out, other text as it is, binary as hex lines.
    static func full(_ data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]), JSONSerialization.isValidJSONObject(json),
           let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: pretty, as: UTF8.self)
        }
        if let text = text(data) { return text }
        return stride(from: 0, to: min(data.count, 4096), by: 16).map { start in
            let row = data[data.startIndex + start..<data.startIndex + min(start + 16, data.count)]
            return String(format: "%06x  ", start) + row.map { String(format: "%02x", $0) }.joined(separator: " ")
        }.joined(separator: "\n")
    }
}

/// The picked message: where it is, its key and headers, its value laid out.
private struct KafkaRecordView: View {
    let record: KafkaRecord
    let key: String?
    let value: String?
    /// The value's schema registry type and id, when it was written with one.
    let schema: String?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Partition \(record.partition) · offset \(record.offset)").font(.headline)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value ?? "", forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .help("Copy Value")
                    .accessibilityLabel("Copy Value")
                Button(action: close) { Image(systemName: "xmark") }
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            .buttonStyle(.borderless)
            .padding(8)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                        GridRow {
                            Text("Time").foregroundStyle(.secondary)
                            Text(verbatim: record.timestamp.formatted(date: .abbreviated, time: .standard)).textSelection(.enabled)
                        }
                        GridRow {
                            Text("Key").foregroundStyle(.secondary)
                            Text(verbatim: key ?? "—").textSelection(.enabled).lineLimit(4)
                        }
                        if let schema {
                            GridRow {
                                Text("Schema").foregroundStyle(.secondary)
                                Text(verbatim: schema).textSelection(.enabled)
                            }
                        }
                        GridRow {
                            Text("Size").foregroundStyle(.secondary)
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(record.value?.count ?? 0), countStyle: .memory))
                        }
                        if record.compression != .none {
                            GridRow {
                                Text("Compression").foregroundStyle(.secondary)
                                Text(verbatim: record.compression.name)
                            }
                        }
                        ForEach(Array(record.headers.enumerated()), id: \.offset) { _, header in
                            GridRow {
                                Text(verbatim: header.key).foregroundStyle(.secondary)
                                Text(verbatim: header.value.map(KafkaText.line) ?? "null").textSelection(.enabled)
                            }
                        }
                    }
                    .font(.caption)
                    Text(verbatim: value ?? "null")
                        .font(.code(-1))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 5))
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }
}

/// A consumer group: its state, members with their partitions, and how far behind it is on each partition.
private struct KafkaGroupView: View {
    let browser: KafkaBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: browser.pickedGroup ?? "").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { browser.pickedGroup = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            .padding(8)
            if let error = browser.groupError {
                SQLProblem(text: error).padding(.horizontal, 10)
                Spacer()
            } else if let group = browser.group {
                let lags = browser.lags
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    GridRow {
                        Text("State").foregroundStyle(.secondary)
                        // Empty — nobody consuming — is ordinary; Dead and rebalancing are worth a look.
                        Text(verbatim: group.state.isEmpty ? "—" : group.state)
                            .foregroundStyle(["Stable", "Empty", ""].contains(group.state) ? AnyShapeStyle(.primary) : AnyShapeStyle(StudioColor.failure))
                    }
                    if !group.assignor.isEmpty {
                        GridRow {
                            Text("Assignor").foregroundStyle(.secondary)
                            Text(verbatim: group.assignor)
                        }
                    }
                    GridRow {
                        Text("Lag").foregroundStyle(.secondary)
                        Text(verbatim: lags.compactMap(\.lag).reduce(0, +).formatted()).monospacedDigit()
                    }
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                if !group.members.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Members").font(.subheadline.weight(.semibold))
                        ForEach(group.members) { member in
                            HStack(spacing: 6) {
                                Image(systemName: "person").foregroundStyle(.secondary)
                                Text(verbatim: member.clientID)
                                Text(verbatim: member.host).foregroundStyle(.secondary)
                                Text(verbatim: member.assignment.keys.sorted().map { topic in
                                    "\(topic) [\((member.assignment[topic] ?? []).sorted().map(String.init).joined(separator: ","))]"
                                }.joined(separator: " "))
                                .foregroundStyle(.tertiary)
                            }
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                Table(lags) {
                    TableColumn("Topic") { lag in Text(verbatim: lag.topic).lineLimit(1) }
                        .width(min: 100, ideal: 180)
                    TableColumn("Partition") { lag in Text(verbatim: "\(lag.partition)").monospacedDigit() }
                        .width(min: 40, ideal: 60)
                    TableColumn("Committed") { lag in Text(verbatim: lag.committed.formatted()).monospacedDigit() }
                        .width(min: 60, ideal: 90)
                    TableColumn("Latest") { lag in Text(verbatim: lag.latest?.formatted() ?? "—").monospacedDigit() }
                        .width(min: 60, ideal: 90)
                    TableColumn("Lag") { lag in
                        Text(verbatim: lag.lag?.formatted() ?? "—")
                            .monospacedDigit()
                            .foregroundStyle((lag.lag ?? 0) > 0 ? AnyShapeStyle(StudioColor.failure) : AnyShapeStyle(.secondary))
                    }
                    .width(min: 50, ideal: 70)
                }
                .overlay {
                    if lags.isEmpty { note("The group hasn't committed offsets.") }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                Spacer()
            }
        }
    }
}

/// A message to write to a topic.
private struct KafkaProduceSheet: View {
    let state: KafkaTopicState
    let done: (Bool) -> Void
    @State private var partition: Int32?
    @State private var key = ""
    @State private var headers = ""
    @State private var value = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Produce to \(state.name)").font(.headline)
            Form {
                Picker("Partition", selection: $partition) {
                    Text("By key, as Kafka's clients pick").tag(Int32?.none)
                    ForEach(state.topic?.partitions ?? []) { partition in
                        Text(verbatim: "\(partition.index)").tag(Int32?.some(partition.index))
                    }
                }
                TextField("Key", text: $key, prompt: Text("none"))
                TextField("Headers", text: $headers, prompt: Text("name: value, a line each"), axis: .vertical)
                    .lineLimit(1...4)
            }
            .formStyle(.columns)
            Text("Value").font(.subheadline)
            TextEditor(text: $value)
                .font(.code())
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(StudioColor.hairline))
            if let problem = state.problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(3)
            }
            HStack {
                Text("Written to the cluster: every consumer of the topic will read it.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { done(false) }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Produce") {
                    sending = true
                    Task {
                        let sent = await state.produce(partition: partition, key: key, value: value, headers: headerValues)
                        sending = false
                        if sent { done(true) }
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

    private var headerValues: [KafkaHeader] {
        headers.split(whereSeparator: \.isNewline).compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return KafkaHeader(key: name, value: Data(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).utf8))
        }
    }
}

private struct KafkaReadOnlyLabel: View {
    var body: some View {
        ReadOnlyBadge(help: "The project's Kafka server isn't allowed to produce, so this page doesn't either.")
    }
}
