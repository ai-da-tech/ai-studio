import AppKit
import Databases
import StudioArt
import SwiftUI

/// A PostgreSQL's or MySQL's replication, as its Overview tree shows it and with what can be done about it: a primary's
/// standbys, slots, synchronous standbys and logical replication; a standby's receiver, replay paused and resumed, and
/// promotion; a MySQL source's replicas and binary logs, a replica's channels with their threads started and stopped,
/// its source changed or forgotten, read-only switched. Read again every 3 seconds; changes only where the connection
/// isn't read-only.
@MainActor
@Observable
final class SQLReplicationState {
    private(set) var replication: SQLReplication?
    private(set) var statements: SQLReplicationStatements?
    private(set) var error: String?
    private(set) var isLoading = false
    var problem: String?

    func load(_ session: SQLSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            statements = try await session.replicationStatements()
            replication = try await session.replication()
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func watch(_ session: SQLSession) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { await load(session) }
        }
    }

    /// Statements one after another; a failure shows in an alert, and everything is read again.
    func change(_ session: SQLSession, _ statements: [String]) {
        Task {
            do {
                try await session.change(statements)
            } catch {
                problem = error.localizedDescription
            }
            await load(session)
        }
    }
}

struct SQLReplicationPage: View {
    let browser: SQLBrowser
    let session: SQLSession
    @State private var state = SQLReplicationState()
    @State private var sheet: SQLReplicationSheet.Kind?
    @State private var confirm: Confirm?

    enum Confirm: Identifiable {
        case promote
        case dropSlot(String)
        case forget(SQLReplication.Channel)
        case purge(String)
        case failover(String)

        var id: String {
            switch self {
            case .failover(let group): "failover " + group
            case .promote: "promote"
            case .dropSlot(let name): "dropSlot " + name
            case .forget(let channel): "forget " + channel.name
            case .purge(let file): "purge " + file
            }
        }
    }

    private var writes: Bool { !browser.entry.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error, state.replication == nil {
                ContentUnavailableView {
                    Label("Replication can't be read", systemImage: "arrow.triangle.2.circlepath")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else if let replication = state.replication, let statements = state.statements {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if replication.engine == .postgres {
                            postgres(replication, statements)
                        } else if replication.engine == .sqlserver {
                            sqlServer(replication, statements)
                        } else if replication.engine == .clickhouse {
                            clickHouse(replication, statements)
                        } else {
                            mysql(replication, statements)
                        }
                        if !replication.settings.isEmpty { settings(replication) }
                    }
                    .font(.callout)
                    .padding(16)
                    .frame(maxWidth: 980, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            // `-StudioSQLReplication slot|source|promote` opens that sheet or question.
            switch UserDefaults.standard.string(forKey: "StudioSQLReplication") {
            case "slot": sheet = .slot
            case "source": sheet = .source(state.replication?.channels.first)
            case "promote": confirm = .promote
            default: break
            }
            #endif
        }
        .task { await state.watch(session) }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { what in
            if let statements = state.statements {
                switch what {
                case .promote:
                    Button("Promote") { state.change(session, [statements.promote]) }
                case .dropSlot(let name):
                    Button("Drop the Slot", role: .destructive) { state.change(session, [statements.dropSlot(name)]) }
                case .forget(let channel):
                    Button("Forget the Source", role: .destructive) {
                        state.change(session, [statements.replica(start: false, channel: channel.name), statements.forget(channel: channel.name)])
                    }
                case .purge(let file):
                    Button("Purge", role: .destructive) { state.change(session, [statements.purge(before: file)]) }
                case .failover(let group):
                    Button("Fail Over") { state.change(session, [statements.failover(group)]) }
                }
            }
        } message: { what in
            switch what {
            case .promote:
                Text("It stops following its primary for good and starts taking writes. The old primary doesn't know: stop it or make it a standby, or two servers take writes.")
            case .dropSlot:
                Text("The WAL it keeps is freed. A standby or consumer reading through it can't catch up any more once that WAL is gone.")
            case .forget:
                Text("Replication stops and its settings and relay logs are removed; following again needs the source set anew.")
            case .purge:
                Text("The binary logs before it are deleted. A replica still reading them can't catch up, and point-in-time recovery from them is gone.")
            case .failover:
                Text("This replica becomes the group's primary and the primary a secondary, without losing data: it is synchronized. Connections to the old primary's databases are dropped; a listener moves with the group.")
            }
        }
        .sheet(item: $sheet) { kind in
            if let statements = state.statements {
                SQLReplicationSheet(kind: kind, statements: statements, state: state, session: session) { sheet = nil }
            }
        }
    }

    private var confirmTitle: String {
        switch confirm {
        case .promote?: String(localized: "Promote this standby to a primary?")
        case .dropSlot(let name)?: String(localized: "Drop the slot \(name)?")
        case .forget(let channel)?: channel.name.isEmpty ? String(localized: "Forget the source \(channel.source)?")
                                                         : String(localized: "Forget the channel \(channel.name)?")
        case .purge(let file)?: String(localized: "Purge the binary logs before \(file)?")
        case .failover(let group)?: String(localized: "Fail \(group) over to this replica?")
        case nil: ""
        }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 8) {
            if let replication = state.replication {
                Text(verbatim: role(replication)).font(.headline)
                if !replication.position.isEmpty {
                    Text(verbatim: (replication.engine == .postgres ? "WAL " : "binlog ") + replication.position)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .help(replication.engine == .postgres ? "Where this server's WAL is: written on a primary, replayed on a standby" : "Where this server's binary log is written")
                }
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            Text("Every 3 s").font(.caption).foregroundStyle(.tertiary)
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if !writes {
                Label("Read only", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The project's database server is read-only, so this page changes nothing either.")
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func role(_ replication: SQLReplication) -> String {
        switch replication.engine {
        case .postgres:
            return replication.isStandby ? String(localized: "Standby") : String(localized: "Primary")
        case .clickhouse:
            return replication.replicatedTables.isEmpty ? String(localized: "Standalone") : String(localized: "Replicated")
        case .sqlserver:
            let roles = Set(replication.groups.compactMap { $0.local?.role })
            if !replication.hadrEnabled || roles.isEmpty { return String(localized: "Standalone") }
            if roles == ["PRIMARY"] { return String(localized: "Primary") }
            if roles == ["SECONDARY"] { return String(localized: "Secondary") }
            return String(localized: "Primary and Secondary")
        default:
            let follows = !replication.channels.isEmpty
            let serves = !replication.replicas.isEmpty
            if follows && serves { return String(localized: "Replica and Source") }
            if follows { return String(localized: "Replica") }
            return serves ? String(localized: "Source") : String(localized: "Standalone")
        }
    }

    // MARK: PostgreSQL

    @ViewBuilder private func postgres(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        if let receiver = replication.receiver { following(receiver, statements) }
        if !replication.isStandby {
            standbys(replication)
            synchronous(replication, statements)
        }
        slots(replication)
        if !replication.publications.isEmpty || !replication.subscriptions.isEmpty || replication.setting("wal_level") == "logical" {
            logical(replication, statements)
        }
    }

    private func following(_ receiver: SQLReplication.Receiver, _ statements: SQLReplicationStatements) -> some View {
        section("Following", detail: receiver.sender.isEmpty ? nil : String(localized: "the primary at \(receiver.sender)")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                row("Receiver") {
                    Text(verbatim: receiver.status).foregroundStyle(receiver.status == "streaming" ? StudioColor.success : .orange)
                }
                if !receiver.slot.isEmpty { row("Slot") { Text(verbatim: receiver.slot) } }
                row("Received") { mono(receiver.receivedLSN) }
                row("Replayed") {
                    HStack(spacing: 6) {
                        mono(receiver.replayedLSN)
                        if let behind = receiver.replayBehindBytes, behind > 0 {
                            Text("\(OverviewFormat.bytes(behind)) not replayed yet").foregroundStyle(.secondary)
                        }
                    }
                }
                row("Last Replayed Commit") {
                    Text(verbatim: receiver.replayAge.map { String(localized: "\(OverviewFormat.duration($0)) ago") } ?? "—")
                        .help("When the primary has no writes this grows too; it's lag only while there are some.")
                }
                if let since = receiver.sinceMessage { row("Primary Last Heard") { Text("\(OverviewFormat.duration(since)) ago") } }
                row("Replay") {
                    Text(receiver.paused ? (receiver.pauseState == "pause requested" ? "pausing…" : "paused — WAL is received and kept, not applied") : "running")
                        .foregroundStyle(receiver.paused ? Color.orange : .primary)
                }
            }
            if writes {
                HStack {
                    if receiver.paused {
                        Button("Resume Replay") { state.change(session, [statements.resumeReplay]) }
                    } else {
                        Button("Pause Replay") { state.change(session, [statements.pauseReplay]) }
                            .help("Queries here see the data as it is now until replay resumes; the WAL keeps coming.")
                    }
                    Button("Promote…") { confirm = .promote }
                        .help("Make it a primary that takes writes (pg_promote)")
                }
                .controlSize(.small)
            }
        }
    }

    private func standbys(_ replication: SQLReplication) -> some View {
        section("Standbys", detail: replication.standbys.isEmpty ? nil : "\(replication.standbys.count)") {
            if replication.standbys.isEmpty {
                Text("No standby streams from this server.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                    GridRow {
                        header("Name"); header("Client"); header("State"); header("Sync")
                        header("Not Replayed").gridColumnAlignment(.trailing)
                        header("Replay Lag").gridColumnAlignment(.trailing)
                    }
                    ForEach(replication.standbys) { standby in
                        GridRow {
                            Text(verbatim: standby.name.isEmpty ? "—" : standby.name)
                            Text(verbatim: standby.client).foregroundStyle(.secondary)
                            Text(verbatim: standby.state).foregroundStyle(standby.state == "streaming" ? StudioColor.success : .orange)
                            Text(verbatim: standby.sync).foregroundStyle(standby.sync == "async" ? .secondary : .primary)
                            Text(verbatim: OverviewFormat.bytes(standby.behindBytes)).monospacedDigit()
                            Text(verbatim: OverviewFormat.duration(standby.replayLag)).monospacedDigit()
                                .help("Written \(OverviewFormat.duration(standby.writeLag)), flushed \(OverviewFormat.duration(standby.flushLag)), replayed \(OverviewFormat.duration(standby.replayLag)) after a commit here")
                        }
                    }
                }
            }
        }
    }

    private func synchronous(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        let names = replication.setting("synchronous_standby_names") ?? ""
        return section("Synchronous Standbys") {
            HStack(spacing: 8) {
                if names.isEmpty {
                    Text("None: a commit doesn't wait for any standby.").foregroundStyle(.secondary)
                } else {
                    mono(names)
                }
                if writes {
                    Button(names.isEmpty ? "Choose…" : "Change…") { chooseSynchronous(names, statements) }
                        .controlSize(.small)
                }
            }
            if let commit = replication.setting("synchronous_commit") {
                Text("synchronous_commit = \(commit)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func chooseSynchronous(_ names: String, _ statements: SQLReplicationStatements) {
        guard let text = TextPrompt.ask(String(localized: "Synchronous Standbys"),
                                        detail: String(localized: "The standbys a commit waits for, by application_name: FIRST 1 (a, b), ANY 2 (a, b, c), or * for any. Empty: none. A name no standby has makes every commit wait."),
                                        value: names) else { return }
        state.change(session, statements.synchronousStandbys(text))
    }

    private func slots(_ replication: SQLReplication) -> some View {
        section("Replication Slots", detail: replication.slots.isEmpty ? nil : "\(replication.slots.count)") {
            if replication.slots.isEmpty {
                Text("None. A slot keeps the WAL a standby or a logical consumer hasn't read yet.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                    GridRow {
                        header("Slot"); header("Kind"); header("In Use")
                        header("WAL Kept").gridColumnAlignment(.trailing)
                        header("WAL Status"); Color.clear.frame(width: 1, height: 1)
                    }
                    ForEach(replication.slots) { slot in
                        GridRow {
                            Text(verbatim: slot.name + (slot.temporary ? " (temporary)" : ""))
                            Text(verbatim: slot.logical ? "logical · \(slot.plugin) · \(slot.database)" : "physical").foregroundStyle(.secondary)
                            Text(slot.active ? "yes" : "no").foregroundStyle(slot.active ? .primary : Color.orange)
                            Text(verbatim: OverviewFormat.bytes(slot.retained)).monospacedDigit()
                                .foregroundStyle(!slot.active && (slot.retained ?? 0) > 1_073_741_824 ? Color.orange : .primary)
                            Text(verbatim: slot.walStatus.isEmpty ? "—" : slot.walStatus)
                                .foregroundStyle(slot.walStatus == "lost" ? StudioColor.failure : slot.walStatus == "reserved" ? .secondary : Color.orange)
                            if writes, !slot.active {
                                Button { confirm = .dropSlot(slot.name) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.borderless)
                                    .help("Drop the slot")
                            } else {
                                Color.clear.frame(width: 1, height: 1)
                            }
                        }
                    }
                }
                if replication.slots.contains(where: { !$0.active }) {
                    Text("A slot nobody reads keeps WAL until it is dropped; the disk fills if its reader is gone for good.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if writes {
                Button("Create a Slot…") { sheet = .slot }.controlSize(.small)
            }
        }
    }

    private func logical(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        section("Logical Replication") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Publications").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if replication.publications.isEmpty {
                    Text("None in this database.").foregroundStyle(.secondary)
                }
                ForEach(replication.publications) { publication in
                    HStack(spacing: 6) {
                        Text(verbatim: publication.name)
                        Text(publication.allTables ? "all tables" : "\(publication.tables) tables").foregroundStyle(.secondary)
                        Text(verbatim: publication.operations.joined(separator: ", ")).foregroundStyle(.tertiary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Subscriptions").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if replication.subscriptions.isEmpty {
                    Text("None in this database.").foregroundStyle(.secondary)
                }
                ForEach(replication.subscriptions) { subscription in
                    HStack(spacing: 8) {
                        Text(verbatim: subscription.name)
                        Text(verbatim: subscription.publications).foregroundStyle(.secondary)
                        Text(subscription.enabled ? (subscription.running ? "receiving" : "enabled, not running") : "disabled")
                            .foregroundStyle(subscription.enabled && subscription.running ? StudioColor.success : .orange)
                        if let since = subscription.sinceMessage { Text("heard \(OverviewFormat.duration(since)) ago").foregroundStyle(.tertiary) }
                        Spacer()
                        if writes {
                            Button(subscription.enabled ? "Disable" : "Enable") {
                                state.change(session, [statements.subscription(subscription.name, enabled: !subscription.enabled)])
                            }
                            Button("Refresh Tables") { state.change(session, [statements.refresh(subscription.name)]) }
                                .help("Take up tables added to its publications since (REFRESH PUBLICATION)")
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: MySQL, MariaDB

    @ViewBuilder private func mysql(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        section("Following") {
            if replication.channels.isEmpty {
                Text("It doesn't follow a source.").foregroundStyle(.secondary)
                if writes {
                    Button("Follow a Source…") { sheet = .source(nil) }.controlSize(.small)
                }
            }
            ForEach(replication.channels) { channel in
                self.channel(channel, statements)
            }
            if let errant = replication.errantGTIDs {
                Label {
                    Text("Transactions written on this replica itself (\(errant)). Its source never had them; once it becomes a source, replicas that follow it fail on them.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.caption)
            }
        }
        section("Replicas", detail: replication.replicas.isEmpty ? nil : "\(replication.replicas.count)") {
            if replication.replicas.isEmpty {
                Text("No replica reads from this server.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                    GridRow { header("Server"); header("Host"); header("UUID") }
                    ForEach(replication.replicas) { replica in
                        GridRow {
                            Text(verbatim: replica.serverID).monospacedDigit()
                            Text(verbatim: replica.host)
                            mono(replica.uuid.isEmpty ? "—" : replica.uuid).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("A replica is listed with its host when it was started with report_host.").font(.caption).foregroundStyle(.secondary)
            }
        }
        section("Writes") {
            Toggle("Read only: only administrators write", isOn: Binding(get: { replication.readOnly },
                                                                       set: { state.change(session, [statements.readOnly($0)]) }))
            if let superReadOnly = replication.superReadOnly {
                Toggle("Super read only: nobody writes", isOn: Binding(get: { superReadOnly },
                                                                      set: { state.change(session, [statements.readOnly($0, superReadOnly: true)]) }))
            }
            Text("A replica is usually read-only, so nothing written to it by mistake parts it from its source.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .toggleStyle(.checkbox)
        .disabled(!writes)
        binaryLogs(replication)
    }

    private func channel(_ channel: SQLReplication.Channel, _ statements: SQLReplicationStatements) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                if !channel.name.isEmpty { row("Channel") { Text(verbatim: channel.name) } }
                row("Source") { Text(verbatim: channel.user.isEmpty ? channel.source : "\(channel.user)@\(channel.source)").textSelection(.enabled) }
                row("Receiving") { threadState(channel.io) }
                row("Applying") { threadState(channel.sql) }
                row("Behind") {
                    Text(verbatim: channel.behind.map { OverviewFormat.duration($0) } ?? (channel.stopped ? String(localized: "— stopped") : "—"))
                        .foregroundStyle((channel.behind ?? 0) > 60 ? Color.orange : .primary)
                }
                if !channel.state.isEmpty { row("Doing") { Text(verbatim: channel.state).foregroundStyle(.secondary) } }
                if !channel.ioError.isEmpty { row("Receiving Error") { Text(verbatim: channel.ioError).foregroundStyle(StudioColor.failure).textSelection(.enabled) } }
                if !channel.sqlError.isEmpty { row("Applying Error") { Text(verbatim: channel.sqlError).foregroundStyle(StudioColor.failure).textSelection(.enabled) } }
                if channel.autoPosition {
                    row("Received GTIDs") { gtids(channel.retrievedGTIDs) }
                    row("Applied GTIDs") { gtids(channel.executedGTIDs.isEmpty ? (state.replication?.executedGTIDs ?? "") : channel.executedGTIDs) }
                } else {
                    row("Read Up To") { mono(channel.sourceLog.isEmpty ? "—" : channel.sourceLog) }
                    row("Applied Up To") { mono(channel.executedPosition) }
                }
            }
            if writes {
                FlowLayout(spacing: 6) {
                    if channel.stopped {
                        Button("Start Replica") { state.change(session, [statements.replica(start: true, channel: channel.name)]) }
                    } else {
                        Button("Stop Replica") { state.change(session, [statements.replica(start: false, channel: channel.name)]) }
                    }
                    if !channel.stopped && !channel.running {
                        Button("Start Both Threads") { state.change(session, [statements.replica(start: true, channel: channel.name)]) }
                    }
                    Menu("Threads") {
                        Button(channel.io == "No" ? "Start Receiving" : "Stop Receiving") {
                            state.change(session, [statements.replica(start: channel.io == "No", .io, channel: channel.name)])
                        }
                        Button(channel.sql == "No" ? "Start Applying" : "Stop Applying") {
                            state.change(session, [statements.replica(start: channel.sql == "No", .sql, channel: channel.name)])
                        }
                    }
                    .fixedSize()
                    .help("The receiving (IO) and applying (SQL) threads one at a time: stop applying to hold the data still while the log keeps coming")
                    Button("Change the Source…") { sheet = .source(channel) }
                    Button("Forget the Source…") { confirm = .forget(channel) }
                }
                .controlSize(.small)
            }
        }
    }

    private func threadState(_ value: String) -> some View {
        Text(verbatim: value == "Yes" ? String(localized: "running") : value == "No" ? String(localized: "stopped") : value)
            .foregroundStyle(value == "Yes" ? StudioColor.success : value == "No" ? StudioColor.failure : .orange)
    }

    private func gtids(_ text: String) -> some View {
        mono(text.isEmpty ? "—" : text).lineLimit(2).truncationMode(.middle).help(text)
    }

    private func binaryLogs(_ replication: SQLReplication) -> some View {
        section("Binary Logs", detail: replication.binaryLogs.isEmpty ? nil : String(localized: "\(replication.binaryLogs.count), \(OverviewFormat.bytes(replication.binaryLogs.reduce(0) { $0 + $1.size }))")) {
            if replication.setting("log_bin") == "OFF" {
                Text("Off: without them nothing can replicate from this server.").foregroundStyle(.secondary)
            } else {
                if !replication.executedGTIDs.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Executed GTIDs").foregroundStyle(.secondary)
                        gtids(replication.executedGTIDs)
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 4) {
                    ForEach(replication.binaryLogs.suffix(12)) { log in
                        GridRow {
                            mono(log.name)
                            Text(verbatim: OverviewFormat.bytes(log.size)).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            if writes, log.id != replication.binaryLogs.first?.id {
                                Button("Purge Before…") { confirm = .purge(log.name) }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                            } else {
                                Color.clear.frame(width: 1, height: 1)
                            }
                        }
                    }
                }
                if replication.binaryLogs.count > 12 {
                    Text("The last 12 of \(replication.binaryLogs.count).").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: ClickHouse

    @ViewBuilder private func clickHouse(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        section("Keeper") {
            if replication.keeper.isEmpty {
                Text(replication.replicatedTables.isEmpty
                     ? "Not connected to ClickHouse Keeper or ZooKeeper: this server has no replicated tables to keep in step."
                     : "Not connected to Keeper: its replicated tables are read-only until it is back.")
                    .foregroundStyle(replication.replicatedTables.isEmpty ? Color.secondary : StudioColor.failure)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 6) {
                    Circle().fill(StudioColor.success).frame(width: 7, height: 7)
                    mono(replication.keeper)
                }
            }
        }
        section("Replicated Tables", detail: replication.replicatedTables.isEmpty ? nil : "\(replication.replicatedTables.count)") {
            if replication.replicatedTables.isEmpty {
                Text("No Replicated*MergeTree tables here.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                    GridRow {
                        header("Table"); header("Replica"); header("Replicas"); header("Queue"); header("Delay"); header("State"); Color.clear.frame(width: 1, height: 1)
                    }
                    ForEach(replication.replicatedTables) { table in
                        GridRow {
                            Text(verbatim: table.id)
                            HStack(spacing: 4) {
                                mono(table.replica)
                                if table.isLeader { Text("leader").font(.caption2).foregroundStyle(.secondary) }
                            }
                            Text(verbatim: "\(table.active) / \(table.total)")
                                .foregroundStyle(table.active < table.total ? StudioColor.waiting : .primary)
                                .help("Active replicas of all the table has")
                            Text(verbatim: table.queue == 0 ? "—" : String(localized: "\(table.queue): \(table.inserts) inserts, \(table.merges) merges"))
                            mono(table.delay > 0 ? Duration.seconds(table.delay).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)) : "—")
                            VStack(alignment: .leading, spacing: 2) {
                                if table.isReadonly {
                                    Text(table.sessionExpired ? "read-only: Keeper session expired" : "read-only").foregroundStyle(StudioColor.failure)
                                } else if table.lostParts > 0 {
                                    Text("\(table.lostParts) parts lost").foregroundStyle(StudioColor.failure)
                                } else {
                                    Text("in step").foregroundStyle(.secondary)
                                }
                                if !table.problem.isEmpty {
                                    Text(verbatim: table.problem).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2).help(Text(verbatim: table.problem))
                                }
                            }
                            if writes {
                                Menu {
                                    Button("Sync Now") { state.change(session, [statements.replica(.sync, table.database, table.table)]) }
                                        .help("Wait until this replica has every part the others have")
                                    Button("Restart Replica") { state.change(session, [statements.replica(.restart, table.database, table.table)]) }
                                        .help("Reconnect it to Keeper and read its state there again")
                                    Divider()
                                    Button("Stop Fetches") { state.change(session, [statements.replica(.stopFetches, table.database, table.table)]) }
                                    Button("Start Fetches") { state.change(session, [statements.replica(.startFetches, table.database, table.table)]) }
                                    Button("Stop Replication Queue") { state.change(session, [statements.replica(.stopQueue, table.database, table.table)]) }
                                    Button("Start Replication Queue") { state.change(session, [statements.replica(.startQueue, table.database, table.table)]) }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .menuStyle(.button)
                                .menuIndicator(.hidden)
                                .fixedSize()
                            } else {
                                Color.clear.frame(width: 1, height: 1)
                            }
                        }
                    }
                }
            }
        }
        if !replication.queueErrors.isEmpty {
            section("Failing in the Queue", detail: "\(replication.queueErrors.count)") {
                ForEach(replication.queueErrors) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(entry.database).\(entry.table) · \(entry.type) \(entry.part) · " + String(localized: "\(entry.tries) tries"))
                        Text(verbatim: entry.error).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(3).textSelection(.enabled)
                    }
                }
            }
        }
        let clusters = Dictionary(grouping: replication.clusters, by: \.cluster).sorted { $0.key < $1.key }
        if !clusters.isEmpty {
            section("Clusters") {
                ForEach(clusters, id: \.key) { name, hosts in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: name).fontWeight(.semibold)
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 2) {
                            ForEach(hosts) { host in
                                GridRow {
                                    Text("shard \(host.shard), replica \(host.replica)").foregroundStyle(.secondary)
                                    HStack(spacing: 4) {
                                        mono("\(host.host):\(host.port)")
                                        if host.isLocal { Text("this one").font(.caption2).foregroundStyle(.secondary) }
                                    }
                                    if host.errors > 0 {
                                        Text("\(host.errors) errors").foregroundStyle(StudioColor.failure)
                                    } else {
                                        Color.clear.frame(width: 1, height: 1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: SQL Server

    @ViewBuilder private func sqlServer(_ replication: SQLReplication, _ statements: SQLReplicationStatements) -> some View {
        if !replication.hadrEnabled {
            section("Always On") {
                Text("Availability groups are off on this instance. They are turned on in SQL Server Configuration Manager, or on Linux with mssql-conf set hadr.hadrenabled 1, and a restart.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if replication.groups.isEmpty {
            section("Always On") {
                Text("Always On is on, and this instance is a replica of no availability group.").foregroundStyle(.secondary)
            }
        }
        ForEach(replication.groups) { group in
            availabilityGroup(group, statements)
        }
    }

    private func availabilityGroup(_ group: SQLReplication.AvailabilityGroup, _ statements: SQLReplicationStatements) -> some View {
        let local = group.local
        let primaryHere = local?.role == "PRIMARY"
        return section(LocalizedStringKey(group.name), detail: [group.primary.isEmpty ? nil : String(localized: "primary \(group.primary)"),
                                                               group.health.isEmpty ? nil : health(group.health)].compactMap { $0 }.joined(separator: " · ")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    header("Replica"); header("Role"); header("Commit"); header("Failover"); header("Connected"); header("Health"); header("Readable"); Color.clear.frame(width: 1, height: 1)
                }
                ForEach(group.replicas) { replica in
                    GridRow {
                        HStack(spacing: 4) {
                            Text(verbatim: replica.server).fontWeight(replica.isLocal ? .semibold : .regular)
                            if replica.isLocal { Text("this one").font(.caption2).foregroundStyle(.secondary) }
                        }
                        Text(verbatim: words(replica.role))
                        Text(verbatim: words(replica.mode.replacingOccurrences(of: "_COMMIT", with: "")))
                        Text(verbatim: words(replica.failover))
                        Text(verbatim: words(replica.connected)).foregroundStyle(replica.connected == "DISCONNECTED" ? StudioColor.failure : .primary)
                        Text(verbatim: health(replica.health)).foregroundStyle(tone(replica.health))
                        Text(verbatim: words(replica.readable))
                        if writes, primaryHere, replica.mode != "CONFIGURATION_ONLY" {
                            Menu {
                                Button(replica.synchronous ? "Make Asynchronous" : "Make Synchronous") {
                                    state.change(session, statements.availabilityMode(group.name, replica: replica.server, synchronous: !replica.synchronous))
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .menuStyle(.button)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help(replica.synchronous ? "Asynchronous: commits don't wait for it, and it fails over by hand only"
                                                      : "Synchronous: commits wait until it has hardened the log")
                        } else {
                            Color.clear.frame(width: 1, height: 1)
                        }
                    }
                }
            }
            if writes, let local, local.role == "SECONDARY" {
                let synchronized = group.databases.filter(\.isLocal).allSatisfy { $0.state == "SYNCHRONIZED" }
                HStack(spacing: 8) {
                    Button("Fail Over to This Replica…") { confirm = .failover(group.name) }
                        .disabled(!local.synchronous || !synchronized)
                    Text(local.synchronous && synchronized ? "A planned failover, without data loss."
                                                           : "A planned failover needs this replica synchronous and its databases synchronized.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .controlSize(.small)
            }
            if !group.databases.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                    GridRow {
                        header("Database"); header("Replica"); header("State"); header("Health"); header("Send queue"); header("Redo queue"); header("Lag"); Color.clear.frame(width: 1, height: 1)
                    }
                    ForEach(group.databases) { database in
                        GridRow {
                            Text(verbatim: database.name)
                            Text(verbatim: database.server).foregroundStyle(.secondary)
                            HStack(spacing: 4) {
                                Text(verbatim: words(database.state))
                                if database.suspended {
                                    Text("suspended").font(.caption).foregroundStyle(StudioColor.waiting)
                                        .help(Text(verbatim: words(database.suspendReason)))
                                }
                            }
                            Text(verbatim: health(database.health)).foregroundStyle(tone(database.health))
                            mono(database.sendQueueKB.map { ByteCountFormatter.string(fromByteCount: Int64($0 * 1024), countStyle: .binary) } ?? "—")
                            mono(database.redoQueueKB.map { ByteCountFormatter.string(fromByteCount: Int64($0 * 1024), countStyle: .binary) } ?? "—")
                            mono(database.lagSeconds.map { Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)) } ?? "—")
                            if writes, database.isLocal {
                                Button(database.suspended ? "Resume" : "Suspend") {
                                    state.change(session, [statements.dataMovement(database.name, suspend: !database.suspended)])
                                }
                                .controlSize(.small)
                                .help(database.suspended ? "Send (or receive) its log again" : "Stop sending (or receiving) its log; the primary's log grows until it resumes")
                            } else {
                                Color.clear.frame(width: 1, height: 1)
                            }
                        }
                    }
                }
            }
        }
    }

    /// SQL Server's upper-case descriptions in words: SYNCHRONOUS_COMMIT, "synchronous commit".
    private func words(_ text: String) -> String {
        text.isEmpty ? "—" : text.replacingOccurrences(of: "_", with: " ").lowercased()
    }

    private func health(_ text: String) -> String {
        switch text {
        case "HEALTHY": String(localized: "healthy")
        case "PARTIALLY_HEALTHY": String(localized: "partly healthy")
        case "NOT_HEALTHY": String(localized: "not healthy")
        default: words(text)
        }
    }

    private func tone(_ health: String) -> Color {
        switch health {
        case "HEALTHY": StudioColor.success
        case "PARTIALLY_HEALTHY": StudioColor.waiting
        case "NOT_HEALTHY": StudioColor.failure
        default: .secondary
        }
    }

    // MARK: Common

    private func settings(_ replication: SQLReplication) -> some View {
        section("Settings") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 3) {
                ForEach(replication.settings) { setting in
                    GridRow {
                        mono(setting.name).foregroundStyle(.secondary)
                        mono(setting.value.isEmpty ? "—" : setting.value)
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, detail: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.headline)
                if let detail { Text(verbatim: detail).foregroundStyle(.secondary) }
            }
            content()
        }
    }

    private func row<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            content()
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary)
    }

    private func mono(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
    }
}

// MARK: Sheets

struct SQLReplicationSheet: View {
    enum Kind: Identifiable {
        case slot
        /// A new source for a channel, or the first one.
        case source(SQLReplication.Channel?)

        var id: String {
            switch self {
            case .slot: "slot"
            case .source(let channel): "source " + (channel?.name ?? "-")
            }
        }
    }

    let kind: Kind
    let statements: SQLReplicationStatements
    let state: SQLReplicationState
    let session: SQLSession
    let close: () -> Void

    @State private var name = ""
    @State private var logical = false
    @State private var plugin = "pgoutput"
    @State private var host = ""
    @State private var port = "3306"
    @State private var user = ""
    @State private var password = ""
    @State private var autoPosition = true
    @State private var channel = ""
    @State private var start = true
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                form
            }
            .padding(18)
            MongoSheetFooter(problem: problem, working: working, waiting: waiting) {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(action: run) { Text(actionTitle) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(waiting != nil || working)
            }
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: prepare)
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .slot: "Create a Replication Slot"
        case .source(let channel): channel == nil ? "Follow a Source" : "Change the Source"
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch kind {
        case .slot: "Create"
        case .source: start ? "Save and Start" : "Save"
        }
    }

    private func prepare() {
        guard case .source(let existing?) = kind else { return }
        channel = existing.name
        autoPosition = existing.autoPosition
        user = existing.user
        if let colon = existing.source.lastIndex(of: ":") {
            host = String(existing.source[..<colon])
            port = String(existing.source[existing.source.index(after: colon)...])
        } else {
            host = existing.source
        }
    }

    private var waiting: String? {
        switch kind {
        case .slot:
            let name = name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { return String(localized: "Name the slot.") }
            if name.contains(where: { !($0.isLowercase || $0.isNumber || $0 == "_") || !$0.isASCII }) {
                return String(localized: "A slot's name is lower-case letters, digits and _.")
            }
            if state.replication?.slots.contains(where: { $0.name == name }) == true { return String(localized: "\(name) exists already.") }
            if logical, plugin.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Name the output plugin.") }
            return nil
        case .source:
            if host.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Type the source's host.") }
            if Int(port) == nil { return String(localized: "The port is a number.") }
            if user.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Type the user it signs in as.") }
            if password.isEmpty { return String(localized: "Type the user's password.") }
            return nil
        }
    }

    @ViewBuilder private var form: some View {
        switch kind {
        case .slot:
            Form {
                TextField("Name", text: $name, prompt: Text(verbatim: "standby2"))
                Picker("Kind", selection: $logical) {
                    Text("Physical, for a standby").tag(false)
                    Text("Logical, for a consumer of changes").tag(true)
                }
                if logical {
                    TextField("Output Plugin", text: $plugin, prompt: Text(verbatim: "pgoutput"))
                }
            }
            .formStyle(.columns)
            caption(logical ? "It keeps this database's changes from now on for one consumer — a subscription, Debezium, wal2json — decoded by the plugin; it needs wal_level = logical."
                            : "It keeps the WAL from now on until a standby set to use it (primary_slot_name) has read it, so the standby can't fall too far behind.")
        case .source:
            Form {
                TextField("Host", text: $host, prompt: Text(verbatim: "db1.internal"))
                TextField("Port", text: $port)
                TextField("User", text: $user, prompt: Text(verbatim: "repl"))
                SecureField("Password", text: $password)
                if statements.engine == .mysql || channelEditable {
                    TextField(statements.engine == .mariadb ? "Connection" : "Channel", text: $channel, prompt: Text("default"))
                        .disabled(!channelEditable)
                }
                Toggle(statements.engine == .mariadb ? "By GTID (MASTER_USE_GTID = slave_pos)" : "By GTID (SOURCE_AUTO_POSITION)", isOn: $autoPosition)
                Toggle("Start replicating", isOn: $start)
            }
            .formStyle(.columns)
            caption("Replication stops first. The user needs REPLICATION SLAVE on the source; by GTID the replica finds where to go on by itself, which needs GTIDs on at both ends.")
        }
    }

    /// A new source can go to a new channel; a changed one keeps its own.
    private var channelEditable: Bool { if case .source(nil) = kind { true } else { false } }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func run() {
        working = true
        problem = nil
        var work: [String] = []
        switch kind {
        case .slot:
            work = [statements.createSlot(name.trimmingCharacters(in: .whitespaces), logical: logical, plugin: plugin.trimmingCharacters(in: .whitespaces))]
        case .source(let existing):
            let channel = channel.trimmingCharacters(in: .whitespaces)
            work = [statements.changeSource(host: host.trimmingCharacters(in: .whitespaces), port: Int(port) ?? 3306, user: user.trimmingCharacters(in: .whitespaces),
                                            password: password, autoPosition: autoPosition, channel: channel)]
            if existing != nil { work.insert(statements.replica(start: false, channel: channel), at: 0) }
            if start { work.append(statements.replica(start: true, channel: channel)) }
        }
        Task {
            do {
                try await session.change(work)
                await state.load(session)
                close()
            } catch {
                problem = error.localizedDescription
                await state.load(session)
            }
            working = false
        }
    }
}
