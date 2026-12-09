import AppKit
import Databases
import StudioArt
import SwiftUI

typealias ShardedCollection = MongoSession.ShardedCollection
typealias MongoShard = MongoSession.Shard
typealias ShardedDatabase = MongoSession.ShardedDatabase

/// A sharded cluster's sharding, as the mongo-compass extension's cluster commands manage it: the balancer, the
/// sharded collections with their chunks and data per shard, the shards and each database's primary shard.
/// Resharding, unsharding and moving a collection last minutes; they run on a connection of their own, the page
/// follows them through the shards' reports and can stop them.
@MainActor
@Observable
final class MongoShardingState {
    enum Part: String { case collections, shards, databases }

    var part = Part.collections
    var filter = ""
    var pickedCollection: ShardedCollection.ID?
    var pickedShard: MongoShard.ID?
    var pickedDatabase: ShardedDatabase.ID?
    private(set) var sharding: MongoSession.Sharding?
    private(set) var reshardings: [MongoSession.Resharding] = []
    /// Long commands started from this page, by what they do.
    private(set) var running: [String] = []
    private(set) var error: String?
    private(set) var isLoading = false
    /// Counts the reads, so what hangs off them (a collection's chunks) is read again too.
    private(set) var loads = 0
    var problem: String?
    var note: String?

    func load(_ session: MongoSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            sharding = try await session.sharding()
            loads += 1
            reshardings = (try? await session.reshardings()) ?? []
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Reads what's under way every 3 seconds while something is, and everything again once it ends.
    func watch(_ session: MongoSession) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            guard !reshardings.isEmpty || !running.isEmpty else { continue }
            let before = reshardings.count
            reshardings = (try? await session.reshardings()) ?? reshardings
            if reshardings.count < before { await load(session) }
        }
    }

    /// A quick change; a failure shows in an alert.
    func change(_ session: MongoSession, _ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                problem = error.localizedDescription
            }
            await load(session)
        }
    }

    /// A command that may last minutes, on a connection of its own so the page goes on reading.
    func long(_ title: String, uri: String, page session: MongoSession, _ work: @escaping (MongoSession) async throws -> Void) {
        running.append(title)
        Task {
            let worker = MongoSession()
            do {
                _ = try await worker.connect(uri)
                // The shards report it a moment after it starts; the watch carries on from there.
                let first = Task {
                    try? await Task.sleep(for: .seconds(1))
                    self.reshardings = (try? await session.reshardings()) ?? self.reshardings
                }
                defer { first.cancel() }
                try await work(worker)
                note = String(localized: "Done: \(title)")
            } catch {
                problem = error.localizedDescription
            }
            await worker.close()
            running.removeAll { $0 == title }
            await load(session)
        }
    }

    var shownCollections: [ShardedCollection] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (sharding?.collections ?? []).filter { filter.isEmpty || $0.namespace.lowercased().contains(filter) }
    }

    var shownDatabases: [ShardedDatabase] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (sharding?.databases ?? []).filter { filter.isEmpty || $0.name.lowercased().contains(filter) }
    }

    /// A colour per shard, the same in every bar.
    func color(of shard: String) -> Color {
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .yellow, .indigo]
        let index = sharding?.shards.firstIndex { $0.name == shard } ?? 0
        return palette[index % palette.count]
    }
}

struct MongoShardingPage: View {
    let browser: MongoBrowser
    let session: MongoSession
    @State private var state = MongoShardingState()
    @State private var sheet: MongoShardingSheet.Kind?

    private var writes: Bool { !browser.connection.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if !state.reshardings.isEmpty || !state.running.isEmpty {
                underWay
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if let error = state.error, state.sharding == nil {
                ContentUnavailableView {
                    Label("The cluster's sharding can't be read", systemImage: "square.stack.3d.up.slash")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else {
                switch state.part {
                case .collections: collections
                case .shards: shards
                case .databases: databases
                }
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            // `-StudioMongoSharding shards|databases` opens that part; `pick` picks the first row; `shard:db.coll`,
            // `analyze:db.coll`, `window` open their sheet; `zoneRange` the first sharded collection's.
            if let wanted = UserDefaults.standard.string(forKey: "StudioMongoSharding") {
                if wanted == "shards" { state.part = .shards; state.pickedShard = state.sharding?.shards.first?.id }
                if wanted == "databases" { state.part = .databases; state.pickedDatabase = state.sharding?.databases.last?.id }
                if wanted == "pick" { state.pickedCollection = state.sharding?.collections.first?.id }
                if wanted.hasPrefix("shard:") { sheet = .shard(namespace: String(wanted.dropFirst(6))) }
                if wanted.hasPrefix("analyze:") { sheet = .analyze(namespace: String(wanted.dropFirst(8))) }
                if wanted == "window" { sheet = .window }
                if wanted == "zoneRange", let first = state.sharding?.collections.first(where: { $0.key != nil }) {
                    state.pickedCollection = first.id
                    sheet = .zoneRange(first)
                }
            }
            #endif
        }
        .task { await state.watch(session) }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .sheet(item: $sheet) { kind in
            MongoShardingSheet(kind: kind, state: state, browser: browser, session: session) { sheet = nil }
        }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 8) {
            Picker("Show", selection: $state.part) {
                Text("Collections").tag(MongoShardingState.Part.collections)
                Text("Shards").tag(MongoShardingState.Part.shards)
                Text("Databases").tag(MongoShardingState.Part.databases)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if let balancer = state.sharding?.balancer {
                balancerView(balancer)
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            if let note = state.note {
                Text(verbatim: note).foregroundStyle(.secondary).lineLimit(1)
                    .task(id: note) {
                        try? await Task.sleep(for: .seconds(6))
                        if state.note == note { state.note = nil }
                    }
            }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 140)
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if writes {
                Menu {
                    Button("Shard a Collection…") { sheet = .shard(namespace: "") }
                    Button("Move an Unsharded Collection…") { sheet = .move(namespace: "") }
                    Button("Analyze a Shard Key…") { sheet = .analyze(namespace: "") }
                    Divider()
                    Button("Add a Shard…") { sheet = .addShard }
                } label: {
                    Label("New", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Label("Read only", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The project's MongoDB server is read-only, so this page changes nothing either.")
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func balancerView(_ balancer: MongoSession.Balancer) -> some View {
        HStack(spacing: 6) {
            Circle().fill(balancer.isOn ? StudioColor.success : Color.secondary).frame(width: 7, height: 7)
            Text(balancer.isOn ? (balancer.running ? "Balancer: balancing now" : "Balancer: on") : "Balancer: stopped")
            if let window = balancer.window {
                Text("\(window.start)–\(window.stop)")
                    .foregroundStyle(.secondary)
                    .help("The balancer only runs in these hours, the config servers' time")
            }
            if writes {
                Menu {
                    if balancer.isOn {
                        Button("Stop the Balancer") { state.change(session) { try await session.setBalancer(running: false) } }
                    } else {
                        Button("Start the Balancer") { state.change(session) { try await session.setBalancer(running: true) } }
                    }
                    Button("Balancing Hours…") { sheet = .window }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Start or stop the balancer, or limit its hours")
            }
        }
        .lineLimit(1)
    }

    /// Reshards, unshards and moves running on the cluster, and long commands started here.
    private var underWay: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(state.reshardings) { resharding in
                HStack(spacing: 8) {
                    ProgressView(value: resharding.fraction ?? 0)
                        .progressViewStyle(.linear)
                        .frame(width: 90)
                        .opacity(resharding.fraction == nil ? 0.4 : 1)
                    Text(verbatim: "\(kindName(resharding.kind)) \(resharding.namespace)").fontWeight(.medium)
                    Text(verbatim: details(resharding)).foregroundStyle(.secondary)
                    Spacer()
                    if writes {
                        Button("Stop") { state.change(session) { try await session.abort(resharding) } }
                            .help("Abort it; the collection stays as it was")
                    }
                }
            }
            ForEach(state.running.filter { title in !state.reshardings.contains { title.contains($0.namespace) } }, id: \.self) { title in
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: title)
                    Spacer()
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.06))
    }

    private func kindName(_ kind: String) -> String {
        switch kind {
        case "unshardCollection": String(localized: "Unsharding")
        case "moveCollection": String(localized: "Moving")
        default: String(localized: "Resharding")
        }
    }

    private func details(_ resharding: MongoSession.Resharding) -> String {
        var parts = [Array(Set(resharding.states)).sorted().joined(separator: ", ")]
        if let fraction = resharding.fraction { parts.append(fraction.formatted(.percent.precision(.fractionLength(0)))) }
        parts.append(Duration.seconds(resharding.elapsedSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))
        if let remaining = resharding.remainingSeconds, remaining > 0 {
            parts.append(String(localized: "about \(Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))) left"))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Collections

    private var collections: some View {
        RememberedSplit(storageKey: "MongoShardingShare", minLeading: 440, minTrailing: 300, defaultFraction: 0.36, hidesTrailing: pickedCollection == nil) {
            VStack(spacing: 0) {
                Table(state.shownCollections, selection: $state.pickedCollection) {
                    TableColumn("Collection") { collection in
                        Text(verbatim: collection.namespace).lineLimit(1).truncationMode(.middle)
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Shard Key") { collection in
                        Text(verbatim: collection.key == nil ? String(localized: "unsharded") : collection.keyText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(collection.key == nil ? .secondary : .primary)
                            .lineLimit(1)
                    }
                    .width(min: 90, ideal: 150)
                    TableColumn("Chunks") { collection in
                        Text(verbatim: "\(collection.totalChunks)").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 50, ideal: 56)
                    TableColumn("Spread") { collection in
                        MongoShardBar(state: state, parts: spread(collection))
                            .help(spreadHelp(collection))
                    }
                    .width(min: 80, ideal: 140)
                    TableColumn("Data") { collection in
                        Text(verbatim: OverviewFormat.bytes(collection.totalBytes)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .width(min: 50, ideal: 70)
                    TableColumn("Balancing") { collection in
                        Text(collection.balancing ? "on" : "off").foregroundStyle(collection.balancing ? .secondary : Color.orange)
                    }
                    .width(min: 72, ideal: 80)
                }
                .contextMenu(forSelectionType: ShardedCollection.ID.self) { ids in
                    if let collection = state.sharding?.collections.first(where: { ids.first == $0.id }) {
                        collectionMenu(collection)
                    }
                }
                .overlay {
                    if state.sharding != nil, state.shownCollections.isEmpty {
                        VStack(spacing: 8) {
                            Text(state.filter.isEmpty ? "No sharded collections yet." : "No collections match.").foregroundStyle(.secondary)
                            if writes, state.filter.isEmpty { Button("Shard a Collection…") { sheet = .shard(namespace: "") } }
                        }
                    }
                }
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                legend
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } trailing: {
            if let pickedCollection {
                collectionDetail(pickedCollection).id(pickedCollection.id)
            } else {
                Color.clear
            }
        }
    }

    private var pickedCollection: ShardedCollection? { state.sharding?.collections.first { $0.id == state.pickedCollection } }

    /// The share of data each shard owns, or of chunks while nothing is counted.
    private func spread(_ collection: ShardedCollection) -> [(shard: String, value: Double)] {
        let shards = state.sharding?.shards.map(\.name) ?? []
        if collection.totalBytes > 0 { return shards.map { ($0, collection.owned[$0]?.bytes ?? 0) } }
        return shards.map { ($0, Double(collection.chunks[$0] ?? 0)) }
    }

    private func spreadHelp(_ collection: ShardedCollection) -> String {
        (state.sharding?.shards ?? []).map { shard in
            let owned = collection.owned[shard.name]
            return String(localized: "\(shard.name): \(collection.chunks[shard.name] ?? 0) chunks · \(OverviewFormat.bytes(owned?.bytes ?? 0)) · \(OverviewFormat.count(owned?.documents ?? 0))")
        }
        .joined(separator: "\n")
    }

    private var legend: some View {
        HStack(spacing: 12) {
            Text("\(state.shownCollections.count) collections")
            Spacer()
            ForEach(state.sharding?.shards ?? []) { shard in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(state.color(of: shard.name)).frame(width: 9, height: 9)
                    Text(verbatim: shard.name)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    @ViewBuilder private func collectionMenu(_ collection: ShardedCollection) -> some View {
        Button("Copy Namespace") { copy(collection.namespace) }
        if writes {
            Divider()
            if collection.key != nil {
                Button(collection.balancing ? "Stop Balancing It" : "Balance It Again") {
                    state.change(session) { try await session.setBalancing(collection.namespace, enabled: !collection.balancing) }
                }
                Button("Reshard…") { sheet = .reshard(collection) }
                Button("Refine the Key…") { sheet = .refine(collection) }
                Button("Unshard…") { sheet = .unshard(collection) }
            } else {
                Button("Shard…") { sheet = .shard(namespace: collection.namespace) }
                Button("Move to Another Shard…") { sheet = .move(namespace: collection.namespace) }
            }
            Button("Analyze a Shard Key…") { sheet = .analyze(namespace: collection.namespace) }
        }
    }

    private func collectionDetail(_ collection: ShardedCollection) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: collection.namespace).font(.title3.weight(.semibold)).textSelection(.enabled)
                    if let _ = collection.key {
                        Text(verbatim: collection.keyText + (collection.unique ? " · unique" : ""))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Text("Unsharded; the cluster keeps it on one shard.").foregroundStyle(.secondary)
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                    GridRow {
                        Text("Shard").foregroundStyle(.secondary)
                        Text("Chunks").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text("Documents").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text("Data").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    }
                    ForEach(state.sharding?.shards ?? []) { shard in
                        GridRow {
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2).fill(state.color(of: shard.name)).frame(width: 9, height: 9)
                                Text(verbatim: shard.name)
                            }
                            Text(verbatim: "\(collection.chunks[shard.name] ?? 0)").monospacedDigit()
                            Text(verbatim: OverviewFormat.count(collection.owned[shard.name]?.documents ?? 0)).monospacedDigit()
                            Text(verbatim: OverviewFormat.bytes(collection.owned[shard.name]?.bytes ?? 0)).monospacedDigit()
                        }
                    }
                }
                .font(.callout)
                if collection.key != nil {
                    HStack(spacing: 6) {
                        Text("Balancing")
                        Text(collection.balancing ? "on" : "off — its chunks stay where they are").foregroundStyle(collection.balancing ? .secondary : Color.orange)
                    }
                    .font(.callout)
                }
                if writes {
                    FlowLayout(spacing: 6) {
                        if collection.key != nil {
                            Button(collection.balancing ? "Stop Balancing It" : "Balance It Again") {
                                state.change(session) { try await session.setBalancing(collection.namespace, enabled: !collection.balancing) }
                            }
                            Button("Reshard…") { sheet = .reshard(collection) }
                            Button("Refine the Key…") { sheet = .refine(collection) }
                            Button("Unshard…") { sheet = .unshard(collection) }
                            Button("Analyze a Shard Key…") { sheet = .analyze(namespace: collection.namespace) }
                        } else {
                            Button("Shard…") { sheet = .shard(namespace: collection.namespace) }
                            Button("Move to Another Shard…") { sheet = .move(namespace: collection.namespace) }
                        }
                    }
                    .controlSize(.small)
                }
                if collection.key != nil {
                    zoneRanges(collection)
                    MongoChunkList(collection: collection, state: state, session: session, writes: writes).id(collection.id)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func zoneRanges(_ collection: ShardedCollection) -> some View {
        let ranges = state.sharding?.zoneRanges.filter { $0.namespace == collection.namespace } ?? []
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Zone Ranges").font(.headline)
                Spacer()
                if writes {
                    Button("Add a Zone Range…") { sheet = .zoneRange(collection) }.controlSize(.small)
                }
            }
            if ranges.isEmpty {
                Text("None: the balancer may put any chunk on any shard.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(ranges) { range in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: range.zone).font(.callout.weight(.medium))
                    Text(verbatim: zoneShards(range.zone)).font(.callout).foregroundStyle(.secondary)
                    Text(verbatim: range.rangeText)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(range.minText + " ≤ key < " + range.maxText)
                    Spacer(minLength: 0)
                    if writes {
                        Button {
                            state.change(session) { try await session.updateZoneRange(range.namespace, min: range.min, max: range.max, zone: nil) }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove the Range")
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    /// The shards of a zone, or a warning when none is in it.
    private func zoneShards(_ zone: String) -> String {
        let shards = state.sharding?.shards.filter { $0.zones.contains(zone) }.map(\.name) ?? []
        return shards.isEmpty ? String(localized: "(no shard in it)") : "(" + shards.joined(separator: ", ") + ")"
    }

    // MARK: Shards

    private var shards: some View {
        RememberedSplit(storageKey: "MongoShardShare", minLeading: 420, minTrailing: 280, defaultFraction: 0.36, hidesTrailing: pickedShard == nil) {
            Table(state.sharding?.shards ?? [], selection: $state.pickedShard) {
                TableColumn("Shard") { shard in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(state.color(of: shard.name)).frame(width: 9, height: 9)
                        Text(verbatim: shard.name)
                        if shard.draining { Text("draining").font(.caption).foregroundStyle(.orange) }
                    }
                }
                .width(min: 90, ideal: 120)
                TableColumn("Hosts") { shard in
                    Text(verbatim: shard.host).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                .width(min: 120, ideal: 240)
                TableColumn("Sharded Data") { shard in
                    Text(verbatim: OverviewFormat.bytes(shard.ownedBytes)).monospacedDigit()
                }
                .width(min: 90, ideal: 96)
                TableColumn("Primary For") { shard in
                    Text(verbatim: shard.primaryOf.isEmpty ? "—" : "\(shard.primaryOf.count)").monospacedDigit().foregroundStyle(.secondary)
                        .help(shard.primaryOf.joined(separator: ", "))
                }
                .width(min: 80, ideal: 90)
                TableColumn("Zones") { shard in
                    Text(verbatim: shard.zones.isEmpty ? "—" : shard.zones.joined(separator: ", ")).foregroundStyle(.secondary)
                }
                .width(min: 60, ideal: 100)
            }
            .contextMenu(forSelectionType: MongoShard.ID.self) { ids in
                if let shard = state.sharding?.shards.first(where: { ids.first == $0.id }) {
                    Button("Copy Hosts") { copy(shard.host) }
                    if writes {
                        Divider()
                        Button("Add to a Zone…") { addZone(shard) }
                        Button(shard.draining ? "Check the Removal…" : "Remove the Shard…") { sheet = .removeShard(shard) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } trailing: {
            if let pickedShard {
                shardDetail(pickedShard).id(pickedShard.id)
            } else {
                Color.clear
            }
        }
    }

    private var pickedShard: MongoShard? { state.sharding?.shards.first { $0.id == state.pickedShard } }

    private func shardDetail(_ shard: MongoShard) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: shard.name).font(.title3.weight(.semibold))
                    Text(verbatim: shard.host).foregroundStyle(.secondary).textSelection(.enabled)
                    if shard.draining {
                        Text("Draining: its chunks are being moved to the other shards before it goes.").foregroundStyle(.orange)
                    }
                }
                Text("\(OverviewFormat.bytes(shard.ownedBytes)) of sharded data · \(OverviewFormat.count(shard.ownedDocuments)) documents").font(.callout)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Primary Shard Of").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if shard.primaryOf.isEmpty { Text("No database.").foregroundStyle(.secondary) }
                    ForEach(shard.primaryOf, id: \.self) { database in
                        HStack {
                            Text(verbatim: database)
                            Spacer()
                            if writes { Button("Move…") { sheet = .movePrimary(database) }.buttonStyle(.borderless) }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Zones").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if shard.zones.isEmpty { Text("None.").foregroundStyle(.secondary) }
                    ForEach(shard.zones, id: \.self) { zone in
                        HStack {
                            Text(verbatim: zone)
                            Spacer()
                            if writes {
                                Button { state.change(session) { try await session.removeShard(shard.name, fromZone: zone) } } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.borderless)
                                    .help("Take the shard out of this zone")
                            }
                        }
                    }
                    if writes { Button("Add to a Zone…") { addZone(shard) }.controlSize(.small) }
                }
                if writes {
                    Button(shard.draining ? "Check the Removal…" : "Remove the Shard…", role: .destructive) { sheet = .removeShard(shard) }
                        .controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func addZone(_ shard: MongoShard) {
        guard let zone = TextPrompt.ask(String(localized: "Add \(shard.name) to a Zone"),
                                        detail: String(localized: "A zone's name; ranges of a collection's key can then be kept on the zone's shards."), value: ""),
              !zone.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        state.change(session) { try await session.addShard(shard.name, toZone: zone.trimmingCharacters(in: .whitespaces)) }
    }

    // MARK: Databases

    private var databases: some View {
        RememberedSplit(storageKey: "MongoShardDatabaseShare", minLeading: 380, minTrailing: 260, defaultFraction: 0.36, hidesTrailing: pickedDatabase == nil) {
            databaseTable
        } trailing: {
            if let pickedDatabase {
                databaseDetail(pickedDatabase).id(pickedDatabase.id)
            } else {
                Color.clear
            }
        }
    }

    private var pickedDatabase: ShardedDatabase? { state.sharding?.databases.first { $0.id == state.pickedDatabase } }

    private func databaseDetail(_ database: ShardedDatabase) -> some View {
        let known = state.sharding?.collections.filter { $0.database == database.name } ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: database.name).font(.title3.weight(.semibold))
                    HStack(spacing: 5) {
                        Text("Primary shard")
                        RoundedRectangle(cornerRadius: 2).fill(state.color(of: database.primary)).frame(width: 9, height: 9)
                        Text(verbatim: database.primary)
                    }
                    .foregroundStyle(.secondary)
                }
                Text("Its unsharded collections live on the primary shard, unless one was moved to another.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !known.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Sharded or Moved").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(known) { collection in
                            Button {
                                state.part = .collections
                                state.pickedCollection = collection.id
                            } label: {
                                HStack {
                                    Text(verbatim: collection.collection)
                                    Spacer()
                                    Text(verbatim: collection.key == nil ? String(localized: "unsharded") : collection.keyText)
                                        .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Show it under Collections")
                        }
                    }
                }
                if writes {
                    Button("Move the Primary…") { sheet = .movePrimary(database.name) }.controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var databaseTable: some View {
        Table(state.shownDatabases, selection: $state.pickedDatabase) {
            TableColumn("Database") { database in Text(verbatim: database.name) }
                .width(min: 120, ideal: 220)
            TableColumn("Primary Shard") { database in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(state.color(of: database.primary)).frame(width: 9, height: 9)
                    Text(verbatim: database.primary)
                }
                .help("Where its unsharded collections live")
            }
            .width(min: 90, ideal: 140)
            TableColumn("Sharded Collections") { database in
                Text(verbatim: "\(state.sharding?.collections.filter { $0.database == database.name && $0.key != nil }.count ?? 0)")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 110)
        }
        .contextMenu(forSelectionType: ShardedDatabase.ID.self) { ids in
            if let name = ids.first {
                Button("Copy Name") { copy(name) }
                if writes {
                    Divider()
                    Button("Move the Primary…") { sheet = .movePrimary(name) }
                }
            }
        } primaryAction: { ids in
            if writes, let name = ids.first { sheet = .movePrimary(name) }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Each shard's share as one bar.
struct MongoShardBar: View {
    let state: MongoShardingState
    let parts: [(shard: String, value: Double)]

    var body: some View {
        let total = parts.reduce(0) { $0 + $1.value }
        GeometryReader { geometry in
            HStack(spacing: 1) {
                if total > 0 {
                    ForEach(parts.filter { $0.value > 0 }, id: \.shard) { part in
                        Rectangle().fill(state.color(of: part.shard))
                            .frame(width: max(2, (geometry.size.width - CGFloat(parts.count)) * part.value / total))
                    }
                } else {
                    Rectangle().fill(Color.secondary.opacity(0.2))
                }
            }
            .frame(height: 8)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

// MARK: - Sheets

struct MongoShardingSheet: View {
    enum Kind: Identifiable {
        case shard(namespace: String)
        case move(namespace: String)
        case analyze(namespace: String)
        case reshard(ShardedCollection)
        case refine(ShardedCollection)
        case unshard(ShardedCollection)
        case movePrimary(String)
        case addShard
        case removeShard(MongoShard)
        case window
        case zoneRange(ShardedCollection)

        var id: String {
            switch self {
            case .shard(let namespace): "shard " + namespace
            case .move(let namespace): "move " + namespace
            case .analyze(let namespace): "analyze " + namespace
            case .reshard(let collection): "reshard " + collection.id
            case .refine(let collection): "refine " + collection.id
            case .unshard(let collection): "unshard " + collection.id
            case .movePrimary(let database): "movePrimary " + database
            case .addShard: "addShard"
            case .removeShard(let shard): "removeShard " + shard.id
            case .window: "window"
            case .zoneRange(let collection): "zoneRange " + collection.id
            }
        }
    }

    let kind: Kind
    let state: MongoShardingState
    let browser: MongoBrowser
    let session: MongoSession
    let close: () -> Void

    @State private var namespace = ""
    @State private var key = ""
    @State private var unique = false
    @State private var shard = ""
    @State private var name = ""
    @State private var start = "01:00"
    @State private var stop = "05:00"
    @State private var anyTime = false
    @State private var typed = ""
    @State private var zone = ""
    @State private var lower = ""
    @State private var upper = ""
    @State private var analysis: MongoSession.ShardKeyAnalysis?
    @State private var removal: MongoSession.ShardRemoval?
    @State private var working = false
    @State private var problem: String?

    private var shards: [String] { state.sharding?.shards.map(\.name) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                form
            }
            .padding(18)
            MongoSheetFooter(problem: problem, working: working, waiting: waiting) {
                Button(isDoneOnly ? "Done" : "Cancel", action: close).keyboardShortcut(.cancelAction)
                if !isDoneOnly {
                    Button(action: run) { Text(actionTitle) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(waiting != nil || working)
                }
            }
        }
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: prepare)
    }

    /// Analysis has results to read, not a change to confirm; a removal once done likewise.
    private var isDoneOnly: Bool { removal?.state == "completed" }

    private func prepare() {
        switch kind {
        case .shard(let namespace), .move(let namespace), .analyze(let namespace):
            self.namespace = namespace
        case .reshard(let collection), .refine(let collection):
            namespace = collection.namespace
            key = collection.keyText
        case .unshard(let collection):
            namespace = collection.namespace
            shard = state.sharding?.databases.first { $0.name == collection.database }?.primary ?? shards.first ?? ""
        case .movePrimary(let database):
            shard = shards.first { $0 != state.sharding?.databases.first { $0.name == database }?.primary } ?? ""
        case .removeShard:
            break
        case .addShard:
            break
        case .window:
            if let window = state.sharding?.balancer.window { (start, stop) = window }
        case .zoneRange(let collection):
            zone = state.sharding?.zones.first ?? ""
            if let key = collection.key {
                lower = BSON.document(MongoSession.extremeBound(key, max: false)).shell(width: 10_000)
                upper = BSON.document(MongoSession.extremeBound(key, max: true)).shell(width: 10_000)
            }
        }
        if case .move(let namespace) = kind, let database = namespace.split(separator: ".").first.map(String.init) {
            let primary = state.sharding?.databases.first { $0.name == database }?.primary
            shard = shards.first { $0 != primary } ?? ""
        }
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .shard: "Shard a Collection"
        case .move: "Move an Unsharded Collection"
        case .analyze: "Analyze a Shard Key"
        case .reshard(let collection): "Reshard \(collection.namespace)"
        case .refine(let collection): "Refine the Key of \(collection.namespace)"
        case .unshard(let collection): "Unshard \(collection.namespace)"
        case .movePrimary(let database): "Move the Primary Shard of \(database)"
        case .addShard: "Add a Shard"
        case .removeShard(let shard): "Remove \(shard.name)"
        case .window: "Balancing Hours"
        case .zoneRange(let collection): "Add a Zone Range to \(collection.namespace)"
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch kind {
        case .shard: "Shard"
        case .move: "Move"
        case .analyze: "Analyze"
        case .reshard: "Reshard"
        case .refine: "Refine"
        case .unshard: "Unshard"
        case .movePrimary: "Move"
        case .addShard: "Add"
        case .removeShard: removal == nil ? "Start Draining" : "Check Again"
        case .window: "Save"
        case .zoneRange: "Add"
        }
    }

    private var namespaceProblem: String? {
        let parts = namespace.split(separator: ".", maxSplits: 1)
        return parts.count == 2 && !parts[1].isEmpty ? nil : String(localized: "Name the collection as database.collection.")
    }

    private var waiting: String? {
        switch kind {
        case .shard, .analyze, .reshard, .refine:
            if let problem = namespaceProblem { return problem }
            if key.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Type the shard key.") }
            if case .refine(let collection) = kind, key.trimmingCharacters(in: .whitespaces) == collection.keyText {
                return String(localized: "Add fields after the current ones.")
            }
            return nil
        case .move:
            if let problem = namespaceProblem { return problem }
            return shard.isEmpty ? String(localized: "Choose the shard.") : nil
        case .unshard(let collection):
            return typed == collection.collection ? nil : String(localized: "Type the collection's name to unshard it.")
        case .movePrimary:
            return shard.isEmpty ? String(localized: "Choose the shard.") : nil
        case .addShard:
            return name.contains("/") ? nil : String(localized: "Type the shard's replica set as name/host:port,…")
        case .removeShard(let shard):
            return removal != nil || typed == shard.name ? nil : String(localized: "Type the shard's name to start removing it.")
        case .window:
            if anyTime { return nil }
            return MongoSession.isWindowTime(start) && MongoSession.isWindowTime(stop) ? nil : String(localized: "Hours as HH:MM.")
        case .zoneRange(let collection):
            if state.sharding?.zones.isEmpty ?? true { return String(localized: "No zones yet: add a shard to a zone under Shards first.") }
            guard let key = collection.key else { return nil }
            do {
                _ = try MongoSession.keyBound(lower, key: key)
                _ = try MongoSession.keyBound(upper, key: key)
            } catch {
                return error.localizedDescription
            }
            return nil
        }
    }

    @ViewBuilder private var form: some View {
        switch kind {
        case .shard:
            Form {
                namespaceField
                keyField
                Toggle("Unique", isOn: $unique)
            }
            .formStyle(.columns)
            caption("An index beginning with the key is made if the collection is empty, otherwise it must exist. { field: \"hashed\" } spreads writes evenly; a range key keeps near values together.")
        case .analyze:
            Form {
                namespaceField
                keyField
            }
            .formStyle(.columns)
            caption("How the key would spread the documents: how many distinct values, the most common ones, whether it grows with time. An index beginning with the key must exist.")
            if let analysis { analysisView(analysis) }
        case .reshard:
            Form { keyField }.formStyle(.columns)
            caption("The whole collection is copied under the new key while it stays in use; it lasts at least 5 minutes (the cluster's resharding minimum) and needs room for a second copy. It can be stopped from the page.")
        case .refine(let collection):
            Form { keyField }.formStyle(.columns)
            caption("Fields are added after \(collection.keyText); an index on the whole new key must exist. Nothing is moved.")
        case .unshard(let collection):
            Form {
                Picker("To Shard", selection: $shard) { ForEach(shards, id: \.self) { Text(verbatim: $0).tag($0) } }
                TextField(text: $typed, prompt: Text(verbatim: collection.collection)) { Text("Name") }
            }
            .formStyle(.columns)
            caption("All its documents are gathered on one shard (MongoDB 8); it lasts at least 5 minutes and can be stopped from the page.")
        case .move:
            Form {
                namespaceField
                Picker("To Shard", selection: $shard) { ForEach(shards, id: \.self) { Text(verbatim: $0).tag($0) } }
            }
            .formStyle(.columns)
            caption("An unsharded collection is copied to the shard while it stays in use (MongoDB 8); it lasts at least 5 minutes.")
        case .movePrimary(let database):
            Form {
                Picker("To Shard", selection: $shard) {
                    ForEach(shards.filter { $0 != state.sharding?.databases.first { $0.name == database }?.primary }, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            .formStyle(.columns)
            caption("The database's unsharded collections are copied to the shard; writes to them wait while it runs.")
        case .addShard:
            Form {
                TextField("Replica Set", text: $name, prompt: Text(verbatim: "shard3/host1:27017,host2:27017"))
            }
            .formStyle(.columns)
            caption("The members of a replica set started with --shardsvr; the shard takes the set's name.")
        case .removeShard(let shard):
            if let removal {
                removalView(removal)
            } else {
                Form {
                    TextField(text: $typed, prompt: Text(verbatim: shard.name)) { Text("Name") }
                }
                .formStyle(.columns)
                caption(shard.primaryOf.isEmpty ? "Its chunks are moved to the other shards; it can be checked again until it's empty and gone."
                                                : "Its chunks are moved to the other shards. It's the primary of \(shard.primaryOf.joined(separator: ", ")): move those first or once it has drained.")
            }
        case .window:
            Form {
                Toggle("At any time", isOn: $anyTime)
                if !anyTime {
                    TextField("From", text: $start, prompt: Text(verbatim: "01:00"))
                    TextField("Until", text: $stop, prompt: Text(verbatim: "05:00"))
                }
            }
            .formStyle(.columns)
            caption("Hours of the config servers' clock; the balancer moves chunks only then. A window past midnight, such as 23:00 to 04:00, works too.")
        case .zoneRange(let collection):
            Form {
                Picker("Zone", selection: $zone) { ForEach(state.sharding?.zones ?? [], id: \.self) { Text(verbatim: $0).tag($0) } }
                TextField("From", text: $lower).font(.system(size: 12, design: .monospaced))
                TextField("Until", text: $upper).font(.system(size: 12, design: .monospaced))
            }
            .formStyle(.columns)
            caption("Documents with \(collection.keyText) from the first bound up to, not including, the second are kept on the zone's shards; the balancer moves the chunks there. MinKey and MaxKey stand for below and above every value.")
        }
    }

    private var namespaceField: some View {
        TextField("Collection", text: $namespace, prompt: Text(verbatim: "database.collection"))
    }

    private var keyField: some View {
        TextField("Shard Key", text: $key, prompt: Text(verbatim: "{ customerId: 1 }"))
            .font(.system(size: 12, design: .monospaced))
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func analysisView(_ analysis: MongoSession.ShardKeyAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                if let documents = analysis.documents { row("Documents", "\(documents)") }
                if let distinct = analysis.distinctValues { row("Distinct values", "\(distinct)") }
                if let unique = analysis.unique { row("Unique", unique ? String(localized: "yes") : String(localized: "no")) }
                if let monotonicity = analysis.monotonicity { row("Grows with time", monotonicity) }
                if let size = analysis.averageDocumentBytes { row("Average document", OverviewFormat.bytes(Double(size))) }
            }
            if !analysis.mostCommon.isEmpty {
                Text("Most common values").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(analysis.mostCommon.prefix(5).enumerated()), id: \.offset) { _, item in
                    HStack {
                        Text(verbatim: item.value).font(.system(size: 11.5, design: .monospaced)).lineLimit(1)
                        Spacer()
                        Text(verbatim: "\(item.count)").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            if let verdict = verdict(analysis) {
                Label(verdict, systemImage: "lightbulb").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value)
        }
    }

    private func verdict(_ analysis: MongoSession.ShardKeyAnalysis) -> String? {
        if let distinct = analysis.distinctValues, distinct < max(2, shards.count * 4) {
            return String(localized: "Few distinct values: the data can't be split into more chunks than that, so it won't spread well.")
        }
        if analysis.monotonicity == "monotonic" {
            return String(localized: "It grows with time: every insert goes to the same shard. A hashed key, or another field first, spreads them.")
        }
        return nil
    }

    private func removalView(_ removal: MongoSession.ShardRemoval) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch removal.state {
            case "completed": Text("Removed: the shard holds nothing and has left the cluster.")
            case "started": Text("Draining has started.")
            default: Text("Still draining.")
            }
            if let chunks = removal.remainingChunks, removal.state != "completed" {
                Text("\(chunks) chunks left to move.").foregroundStyle(.secondary)
            }
            if !removal.databasesToMove.isEmpty {
                Text("Move the primary of \(removal.databasesToMove.joined(separator: ", ")) to another shard; it can't go before.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }

    private func run() {
        working = true
        problem = nil
        let (namespace, key, unique, shard, name, start, stop, anyTime) = (namespace.trimmingCharacters(in: .whitespaces), key, unique, shard, name, start, stop, anyTime)
        let uri = browser.connection.uri
        // Long ones go on in the page, on a connection of their own.
        switch kind {
        case .reshard:
            state.long(String(localized: "Resharding \(namespace)"), uri: uri, page: session) { try await $0.reshardCollection(namespace, key: key) }
            return close()
        case .unshard:
            state.long(String(localized: "Unsharding \(namespace)"), uri: uri, page: session) { try await $0.unshardCollection(namespace, to: shard) }
            return close()
        case .move:
            state.long(String(localized: "Moving \(namespace) to \(shard)"), uri: uri, page: session) { try await $0.moveCollection(namespace, to: shard) }
            return close()
        case .movePrimary(let database):
            state.long(String(localized: "Moving the primary of \(database) to \(shard)"), uri: uri, page: session) { try await $0.movePrimary(database, to: shard) }
            return close()
        default:
            break
        }
        Task {
            do {
                switch kind {
                case .shard:
                    try await session.shardCollection(namespace, key: key, unique: unique)
                    state.pickedCollection = namespace
                case .analyze:
                    analysis = try await session.analyzeShardKey(namespace, key: key)
                    working = false
                    return
                case .refine:
                    try await session.refineShardKey(namespace, key: key)
                case .addShard:
                    try await session.addShard(name, name: nil)
                case .removeShard(let target):
                    removal = try await session.removeShard(target.name)
                    working = false
                    await state.load(session)
                    return
                case .window:
                    try await session.setBalancerWindow(anyTime ? nil : (start, stop))
                case .zoneRange(let collection):
                    let key = collection.key ?? [:]
                    try await session.updateZoneRange(collection.namespace, min: try MongoSession.keyBound(lower, key: key),
                                                      max: try MongoSession.keyBound(upper, key: key), zone: zone)
                default:
                    break
                }
                await state.load(session)
                close()
            } catch {
                problem = error.localizedDescription
            }
            working = false
        }
    }
}

/// A sharded collection's chunks in key order, each with its shard; moved or split from its menu.
struct MongoChunkList: View {
    let collection: MongoSession.ShardedCollection
    let state: MongoShardingState
    let session: MongoSession
    let writes: Bool
    @State private var chunks: [MongoSession.Chunk]?
    @State private var error: String?

    private static let limit = 500

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Chunks").font(.headline)
                if let chunks {
                    Text(verbatim: chunks.count >= Self.limit ? String(localized: "the first \(Self.limit)") : "\(chunks.count)")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if chunks == nil {
                ProgressView().controlSize(.small)
            }
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(chunks ?? []) { chunk in row(chunk) }
            }
        }
        .padding(.top, 4)
        .task(id: state.loads) { await read() }
    }

    private func row(_ chunk: MongoSession.Chunk) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(state.color(of: chunk.shard)).frame(width: 9, height: 9)
            Text(verbatim: chunk.shard).font(.callout).frame(minWidth: 60, alignment: .leading)
            Text(verbatim: chunk.rangeText)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
                .help(chunk.minText + " ≤ key < " + chunk.maxText)
            if chunk.jumbo {
                Text("jumbo").font(.caption).foregroundStyle(.orange)
                    .help("Too big to move as it is; split it first.")
            }
            Spacer(minLength: 0)
            if writes {
                Menu {
                    let others = state.sharding?.shards.map(\.name).filter { $0 != chunk.shard } ?? []
                    ForEach(others, id: \.self) { shard in
                        Button("Move to \(shard)") {
                            state.change(session) { try await session.moveRange(collection.namespace, min: chunk.min, to: shard) }
                        }
                    }
                    Divider()
                    Button("Split at…") { split(chunk) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Move or Split the Chunk")
            }
        }
    }

    private func read() async {
        do {
            chunks = try await session.chunks(of: collection, limit: Self.limit)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func split(_ chunk: MongoSession.Chunk) {
        guard let key = collection.key,
              let text = TextPrompt.ask(String(localized: "Split the Chunk"),
                                        detail: String(localized: "A value of the key inside \(chunk.minText) → \(chunk.maxText); the chunk becomes two there."),
                                        value: chunk.minText),
              !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        do {
            let middle = try MongoSession.keyBound(text, key: key)
            state.change(session) { try await session.split(collection.namespace, at: middle) }
        } catch {
            state.problem = error.localizedDescription
        }
    }
}
