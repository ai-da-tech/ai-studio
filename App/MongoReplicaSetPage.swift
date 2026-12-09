import AppKit
import Databases
import StudioArt
import SwiftUI

typealias ReplicaMember = MongoSession.ReplicaMember

/// A replica set, as the mongo-compass extension's cluster panel manages it: the members with their state, lag and
/// settings; the primary stepped down, a member made primary, frozen, in maintenance or told whom to sync from;
/// members added, changed and removed through a checked reconfig; a member's numbers and log; the feature
/// compatibility version and the default write concern. Commands go to the member they are about, on a connection
/// of their own.
@MainActor
@Observable
final class MongoReplicaSetState {
    enum Detail: String { case status, log }

    private(set) var replicaSet: MongoSession.ReplicaSet?
    private(set) var error: String?
    private(set) var isLoading = false
    var picked: ReplicaMember.ID?
    var detail = Detail.status
    /// What runs now and how far it got.
    private(set) var busy: String?
    var problem: String?
    var note: String?
    private(set) var metrics: [DatabaseOverview.Metric] = []
    private(set) var log: [MongoReplication.LogLine] = []
    private(set) var memberError: String?
    private(set) var memberLoading = false

    func load(_ session: MongoSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            replicaSet = try await session.replicaSet()
            error = nil
            if picked == nil || !(replicaSet?.members.contains { $0.id == picked } ?? false) {
                picked = replicaSet?.members.first(where: \.isPrimary)?.id ?? replicaSet?.members.first?.id
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// States change on their own — elections, members catching up — so the page reads again every 3 seconds.
    func watch(_ session: MongoSession) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { await load(session) }
        }
    }

    var pickedMember: ReplicaMember? { replicaSet?.members.first { $0.id == picked } }

    /// The picked member's numbers or log, from the member itself.
    func loadMember(_ control: MongoReplication) async {
        guard let member = pickedMember, member.healthy else {
            metrics = []
            log = []
            memberError = nil
            return
        }
        memberLoading = true
        defer { memberLoading = false }
        do {
            switch detail {
            case .status: metrics = try await control.status(member.host)
            case .log: log = try await control.log(member.host)
            }
            memberError = nil
        } catch is CancellationError {
        } catch {
            memberError = error.localizedDescription
        }
    }

    /// A command that changes the set; its progress shows above the members, a failure in an alert.
    func run(_ title: String, _ session: MongoSession, _ work: @escaping (@escaping @Sendable (String) -> Void) async throws -> String?) {
        guard busy == nil else { return }
        busy = title
        Task {
            do {
                let report: @Sendable (String) -> Void = { message in Task { @MainActor in self.busy = message } }
                note = try await work(report) ?? String(localized: "Done: \(title)")
            } catch {
                problem = error.localizedDescription
            }
            busy = nil
            await load(session)
        }
    }

    func color(_ member: ReplicaMember) -> Color {
        guard member.healthy else { return StudioColor.failure }
        switch member.state {
        case "PRIMARY": return StudioColor.success
        case "SECONDARY": return StudioColor.accent
        case "ARBITER": return .secondary
        default: return .orange
        }
    }
}

struct MongoReplicaSetPage: View {
    let browser: MongoBrowser
    let session: MongoSession
    @State private var state = MongoReplicaSetState()
    @State private var sheet: MongoReplicaSetSheet.Kind?
    @State private var confirm: Confirm?

    private var writes: Bool { !browser.connection.readOnly }
    private var control: MongoReplication { MongoReplication(uri: browser.connection.uri) }

    enum Confirm: Identifiable {
        case stepDown(ReplicaMember, seconds: Int)
        case makePrimary(ReplicaMember)
        var id: String {
            switch self {
            case .stepDown(let member, let seconds): "down \(member.host) \(seconds)"
            case .makePrimary(let member): "primary \(member.host)"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let busy = state.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: busy).lineLimit(1)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(StudioColor.accent.opacity(0.08))
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
            }
            if let error = state.error, state.replicaSet == nil {
                ContentUnavailableView {
                    Label("The replica set can't be read", systemImage: "server.rack")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else if let set = state.replicaSet {
                RememberedSplit(storageKey: "MongoReplicaShare", minLeading: 440, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: state.pickedMember == nil) {
                    members(set)
                } trailing: {
                    if let member = state.pickedMember {
                        memberDetail(member, in: set).id(member.id)
                    } else {
                        Color.clear
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            // `-StudioMongoReplica secondary|add|config|settings|fcv|concern|log|makePrimary` picks a secondary or opens that sheet
            // (makePrimary: the question about the first secondary; doMakePrimary: the same without asking).
            if let wanted = UserDefaults.standard.string(forKey: "StudioMongoReplica") {
                if wanted == "secondary" || wanted == "log" || wanted == "settings" { state.picked = state.replicaSet?.members.first(where: \.isSecondary)?.id }
                if wanted == "log" { state.detail = .log }
                if wanted == "settings", let member = state.pickedMember { sheet = .settings(member) }
                if wanted == "add" { sheet = .add }
                if wanted == "config" { sheet = .config }
                if wanted == "fcv" { sheet = .featureCompatibility }
                if wanted == "makePrimary", let member = state.replicaSet?.members.first(where: \.isSecondary) { confirm = .makePrimary(member) }
                if wanted == "doMakePrimary", let member = state.replicaSet?.members.first(where: \.isSecondary) { makePrimary(member) }
                if wanted == "concern" { sheet = .writeConcern }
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
            switch what {
            case .stepDown(_, let seconds):
                Button("Step Down") { stepDown(seconds) }.keyboardShortcut(.defaultAction)
            case .makePrimary(let member):
                Button("Make Primary") { makePrimary(member) }.keyboardShortcut(.defaultAction)
            }
        } message: { what in
            switch what {
            case .stepDown(_, let seconds):
                Text("Writes wait while the members elect another primary, usually a few seconds. This one won't stand again for \(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))).")
            case .makePrimary:
                Text("The other secondaries are frozen for the moment and the primary steps down; writes wait for the election, usually a few seconds.")
            }
        }
        .sheet(item: $sheet) { kind in
            MongoReplicaSetSheet(kind: kind, state: state, control: control, serverVersion: browser.serverVersion) {
                sheet = nil
                Task { await state.load(session) }
            }
        }
    }

    private var confirmTitle: String {
        switch confirm {
        case .stepDown(let member, _)?: String(localized: "Step down \(member.host)?")
        case .makePrimary(let member)?: String(localized: "Make \(member.host) the primary?")
        case nil: ""
        }
    }

    private func stepDown(_ seconds: Int) {
        let control = control
        state.run(String(localized: "Stepping down the primary…"), session) { report in
            try await control.stepDown(seconds: seconds)
            report(String(localized: "Waiting for the election…"))
            let primary = try await control.waitForPrimary(nil, seconds: 60)
            return String(localized: "\(primary) is the primary now.")
        }
    }

    private func makePrimary(_ member: ReplicaMember) {
        let control = control
        let host = member.host
        state.run(String(localized: "Making \(host) the primary…"), session) { report in
            try await control.makePrimary(host, report: report)
        }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 10) {
            if let set = state.replicaSet {
                Text(verbatim: set.name).font(.system(size: 12, weight: .semibold))
                Text("\(set.healthy) of \(set.members.count) healthy")
                    .foregroundStyle(set.healthy < set.members.count ? StudioColor.failure : .secondary)
                if let term = set.term {
                    Text("term \(term) · config v\(set.configVersion)")
                        .foregroundStyle(.secondary)
                        .help("The election term counts elections; the configuration's version counts reconfigs")
                }
                settingsMenu(set)
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            if let note = state.note {
                Text(verbatim: note).foregroundStyle(.secondary).lineLimit(1)
                    .task(id: note) {
                        try? await Task.sleep(for: .seconds(8))
                        if state.note == note { state.note = nil }
                    }
            }
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if writes {
                Menu {
                    Button("Add a Member…") { sheet = .add }
                    Button("Edit the Configuration…") { sheet = .config }
                } label: {
                    Label("Configure", systemImage: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(state.busy != nil)
            } else {
                Label("Read only", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The project's MongoDB server is read-only, so this page changes nothing either.")
            }
        }
        .lineLimit(1)
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// The feature compatibility version and the default write concern, each with its menu.
    private func settingsMenu(_ set: MongoSession.ReplicaSet) -> some View {
        Menu {
            if writes {
                Button("Feature Compatibility…") { sheet = .featureCompatibility }
                Button("Default Write Concern…") { sheet = .writeConcern }
            }
        } label: {
            Text(verbatim: [set.featureCompatibility.map { "FCV " + $0 }, "w: " + Self.concernText(set.defaultWriteConcern)].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(writes ? .visible : .hidden)
        .fixedSize()
        .help(set.writeConcernSource == "global"
              ? String(localized: "The feature compatibility version, and the write concern writes get when they name none (set on the cluster)")
              : String(localized: "The feature compatibility version, and the write concern writes get when they name none (MongoDB's own default)"))
    }

    static func concernText(_ concern: BSON.Document?) -> String {
        guard let concern else { return "majority" }
        var parts = [concern["w"].map { $0.stringValue ?? $0.int.map(String.init) ?? "?" } ?? "majority"]
        if let journal = concern["j"]?.boolValue { parts.append("j: \(journal)") }
        if let timeout = concern["wtimeout"]?.int, timeout > 0 { parts.append("\(timeout) ms") }
        return parts.joined(separator: ", ")
    }

    // MARK: Members

    private func members(_ set: MongoSession.ReplicaSet) -> some View {
        Table(set.members, selection: $state.picked) {
            TableColumn("Host") { member in
                HStack(spacing: 6) {
                    Circle().fill(state.color(member)).frame(width: 7, height: 7)
                    Text(verbatim: member.host).layoutPriority(1)
                    if member.isSelf {
                        Text("this connection").font(.caption).foregroundStyle(.secondary)
                            .help("The member the page reads the set from")
                    }
                }
            }
            .width(min: 160, ideal: 190)
            TableColumn("State") { member in
                Text(verbatim: member.healthy ? member.state : String(localized: "down"))
                    .foregroundStyle(state.color(member))
                    .help(member.heartbeatMessage ?? member.state)
            }
            .width(min: 92, ideal: 100)
            TableColumn("Lag") { member in
                Text(verbatim: member.lag.map { Self.seconds($0) } ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(member.lag.map { $0 > 60 ? StudioColor.failure : $0 > 10 ? Color.orange : .secondary } ?? .secondary)
            }
            .width(min: 70, ideal: 88)
            TableColumn("Priority") { member in
                Text(verbatim: MongoReplicaSetPage.number(member.priority)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 56, ideal: 80)
            TableColumn("Votes") { member in
                Text(verbatim: "\(member.votes)").monospacedDigit().foregroundStyle(member.votes == 0 ? Color.orange : .secondary)
            }
            .width(min: 44, ideal: 60)
            TableColumn("Syncs From") { member in
                Text(verbatim: member.syncSource ?? "—").foregroundStyle(.secondary).truncationMode(.middle)
            }
            .width(min: 90, ideal: 110)
            TableColumn("Kind") { member in
                Text(verbatim: Self.flags(member).joined(separator: ", ").ifEmpty("—")).foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 80)
        }
        .contextMenu(forSelectionType: ReplicaMember.ID.self) { ids in
            if let member = set.members.first(where: { $0.id == ids.first }) {
                Button("Copy Host") { copy(member.host) }
                if writes {
                    Divider()
                    actions(member, in: set, asMenu: true)
                }
            }
        }
    }

    static func flags(_ member: ReplicaMember) -> [String] {
        var flags: [String] = []
        if member.arbiter { flags.append(String(localized: "arbiter")) }
        if member.hidden { flags.append(String(localized: "hidden")) }
        if member.delay > 0 { flags.append(String(localized: "delayed \(seconds(Double(member.delay)))")) }
        if !member.buildIndexes { flags.append(String(localized: "no indexes")) }
        flags += member.tags.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return flags
    }

    static func seconds(_ value: Double) -> String {
        Duration.seconds(value.rounded()).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    // MARK: A member

    private func memberDetail(_ member: ReplicaMember, in set: MongoSession.ReplicaSet) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: member.host).font(.title3.weight(.semibold)).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Circle().fill(state.color(member)).frame(width: 7, height: 7)
                        Text(verbatim: member.healthy ? member.state : String(localized: "down")).foregroundStyle(state.color(member))
                        if let message = member.heartbeatMessage {
                            Text(verbatim: message).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                facts(member)
                if writes {
                    FlowLayout(spacing: 6) { actions(member, in: set, asMenu: false) }
                        .controlSize(.small)
                        .disabled(state.busy != nil)
                }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            memberOwn(member)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func facts(_ member: ReplicaMember) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            if let uptime = member.uptime { fact("Up", Self.seconds(uptime)) }
            if let optime = member.optime { fact("Last write", optime.formatted(date: .abbreviated, time: .standard)) }
            if let lag = member.lag { fact("Behind the primary", Self.seconds(lag)) }
            if let election = member.electionDate, member.isPrimary { fact("Primary since", election.formatted(date: .abbreviated, time: .standard)) }
            if let source = member.syncSource { fact("Syncs from", source) }
            if let ping = member.ping { fact("Ping", "\(Self.number(ping)) ms") }
            fact("Priority · votes", "\(Self.number(member.priority)) · \(member.votes)")
            let flags = Self.flags(member)
            if !flags.isEmpty { fact("Kind", flags.joined(separator: ", ")) }
        }
        .font(.callout)
    }

    private func fact(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(verbatim: value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
    }

    /// What can be done to a member in its state, as buttons beside it or as its context menu.
    @ViewBuilder
    private func actions(_ member: ReplicaMember, in set: MongoSession.ReplicaSet, asMenu: Bool) -> some View {
        let control = control
        let host = member.host
        if member.isPrimary {
            Menu("Step Down") {
                Button("For a Minute") { confirm = .stepDown(member, seconds: 60) }
                Button("For 5 Minutes") { confirm = .stepDown(member, seconds: 300) }
                Button("For 15 Minutes") { confirm = .stepDown(member, seconds: 900) }
            }
            .fixedSize()
            .help("The primary steps down and doesn't stand again for that long; the others elect a new one")
        }
        if member.isSecondary && member.healthy {
            Button("Make Primary") { confirm = .makePrimary(member) }
                .disabled(!member.electable)
                .help(member.electable ? String(localized: "Elect this member: the others are frozen for the moment and the primary steps down")
                      : String(localized: "It can't be elected: priority 0, hidden, delayed, without a vote or an arbiter"))
            Menu("Freeze") {
                Button("For a Minute") { state.run(String(localized: "Freezing \(host)…"), session) { _ in try await control.freeze(host, seconds: 60); return nil } }
                Button("For 5 Minutes") { state.run(String(localized: "Freezing \(host)…"), session) { _ in try await control.freeze(host, seconds: 300); return nil } }
                Button("For an Hour") { state.run(String(localized: "Freezing \(host)…"), session) { _ in try await control.freeze(host, seconds: 3600); return nil } }
                Divider()
                Button("Let It Stand Again") {
                    state.run(String(localized: "Unfreezing \(host)…"), session) { _ in try await control.freeze(host, seconds: 0); return String(localized: "\(host) may be elected again.") }
                }
            }
            .fixedSize()
            .help("Keep it from seeking election for a while, as before maintenance on the others")
            let sources = set.members.filter { $0.id != member.id && $0.healthy && !$0.arbiter && ($0.isPrimary || $0.isSecondary) }
            Menu("Sync From") {
                ForEach(sources) { source in
                    Button(source.host) {
                        state.run(String(localized: "Pointing \(host) at \(source.host)…"), session) { _ in
                            _ = try await control.syncFrom(host, source: source.host)
                            return String(localized: "\(host) syncs from \(source.host) until it restarts or the source fails.")
                        }
                    }
                }
            }
            .fixedSize()
            .disabled(sources.isEmpty)
            .help("Copy the oplog from another member for now")
        }
        if member.healthy && (member.isSecondary || member.state == "RECOVERING") {
            let entering = member.isSecondary
            Button(entering ? "Maintenance" : "Leave Maintenance") {
                state.run(entering ? String(localized: "Putting \(host) in maintenance…") : String(localized: "Taking \(host) out of maintenance…"), session) { _ in
                    try await control.maintenance(host, on: entering)
                    return entering ? String(localized: "\(host) is in maintenance: it serves no reads and isn't elected.") : nil
                }
            }
            .help(entering ? "RECOVERING: it serves no reads and can't be elected; replication goes on" : "Back to SECONDARY")
        }
        if !member.arbiter {
            Button("Settings…") { sheet = .settings(member) }
                .help("Priority, vote, hidden, delay, tags")
        }
        if asMenu { Divider() }
        Button("Remove…", role: .destructive) { sheet = .remove(member) }
            .disabled(member.isPrimary)
            .help(member.isPrimary ? String(localized: "Step it down first: the primary can't remove itself") : String(localized: "Take it out of the set's configuration"))
    }

    // MARK: A member's numbers and log

    private func memberOwn(_ member: ReplicaMember) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Show", selection: $state.detail) {
                    Text("Status").tag(MongoReplicaSetState.Detail.status)
                    Text("Log").tag(MongoReplicaSetState.Detail.log)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if state.memberLoading { ProgressView().controlSize(.mini) }
                Button { Task { await state.loadMember(control) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Read again from the member")
                    .accessibilityLabel("Read again")
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if !member.healthy {
                    ContentUnavailableView("The member doesn't answer", systemImage: "bolt.horizontal.circle", description: Text(verbatim: member.heartbeatMessage ?? ""))
                } else if let error = state.memberError {
                    ContentUnavailableView {
                        Label("The member can't be reached from here", systemImage: "network.slash")
                    } description: {
                        Text(verbatim: error)
                    }
                } else if state.detail == .status {
                    statusList
                } else {
                    MongoMemberLog(lines: state.log)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: "\(member.id) \(state.detail.rawValue) \(member.healthy)") { await state.loadMember(control) }
    }

    private var statusList: some View {
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(state.metrics) { metric in
                    GridRow {
                        Text(verbatim: Bundle.main.localizedString(forKey: metric.title, value: metric.title, table: nil))
                            .foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(verbatim: metric.value).monospacedDigit()
                            .foregroundStyle(metric.tone == .warning || metric.tone == .bad ? Color.orange : .primary)
                        Text(verbatim: metric.counter != nil ? String(localized: "since start") : metric.detail ?? "")
                            .foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
            }
            .font(.callout)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

/// A member's recent log, newest first, narrowed by a word, without the routine (connections, checkpoints) unless asked,
/// warnings and errors coloured.
struct MongoMemberLog: View {
    let lines: [MongoReplication.LogLine]
    @State private var filter = ""
    @State private var onlyProblems = false
    @State private var routine = false

    /// Components that speak all the time: connections (NETWORK, ACCESS, CONNPOOL) and WiredTiger's checkpoints.
    static let routine: Set<String> = ["NETWORK", "ACCESS", "CONNPOOL", "WTCHKPT"]

    private var shown: [MongoReplication.LogLine] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return lines.reversed().filter { line in
            (!onlyProblems || ["F", "E", "W"].contains(line.severity))
                && (routine || !Self.routine.contains(line.component))
                && (filter.isEmpty || line.message.lowercased().contains(filter) || line.component.lowercased().contains(filter) || line.details.lowercased().contains(filter))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Filter", text: $filter, prompt: Text("Filter"))
                    .textFieldStyle(.roundedBorder)
                Toggle("Routine", isOn: $routine)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Clients connecting, signing in and leaving — this page among them — and the storage's checkpoints")
                Toggle("Warnings and errors", isOn: $onlyProblems)
                    .toggleStyle(.checkbox)
                    .fixedSize()
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            if shown.isEmpty {
                ContentUnavailableView(lines.isEmpty ? "The log is empty." : "No lines match.", systemImage: "text.alignleft")
            } else {
                List(shown) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if let time = line.time {
                                Text(verbatim: time.formatted(.dateTime.hour().minute().second()))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(verbatim: line.severity).font(.caption.weight(.bold)).foregroundStyle(color(line.severity))
                            Text(verbatim: line.component).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: line.message).lineLimit(2)
                        }
                        if !line.details.isEmpty {
                            Text(verbatim: line.details)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }
                    .font(.callout)
                    .id(line.id)
                }
                .listStyle(.plain)
            }
        }
    }

    private func color(_ severity: String) -> Color {
        switch severity {
        case "F", "E": StudioColor.failure
        case "W": .orange
        default: .secondary
        }
    }
}

// MARK: Sheets

/// Settings of a member, a member added or removed, the whole configuration edited — each checked as the server
/// would check it before it is applied — and the set's feature compatibility version and default write concern.
struct MongoReplicaSetSheet: View {
    enum Kind: Identifiable {
        case settings(ReplicaMember)
        case add
        case remove(ReplicaMember)
        case config
        case featureCompatibility
        case writeConcern

        var id: String {
            switch self {
            case .settings(let member): "settings \(member.host)"
            case .add: "add"
            case .remove(let member): "remove \(member.host)"
            case .config: "config"
            case .featureCompatibility: "fcv"
            case .writeConcern: "concern"
            }
        }
    }

    let kind: Kind
    let state: MongoReplicaSetState
    let control: MongoReplication
    let serverVersion: String?
    let done: () -> Void

    @State private var host = ""
    @State private var memberKind = MongoReplication.NewMember.Kind.member
    @State private var priority = "1"
    @State private var votes = true
    @State private var hidden = false
    @State private var delay = "0"
    @State private var tags = ""
    @State private var configText = ""
    @State private var force = false
    @State private var version = ""
    @State private var w = "majority"
    @State private var journal = false
    @State private var timeout = ""
    @State private var plan: MongoReplication.ReconfigPlan?
    @State private var checking = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                form
                if usesPlan { checks }
            }
            .padding(16)
            MongoSheetFooter(problem: problem, working: working || checking, waiting: waiting) {
                Button("Cancel", role: .cancel) { done() }.keyboardShortcut(.cancelAction)
                Button(actionTitle) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(waiting != nil || working)
            }
        }
        .frame(width: isConfig ? 640 : 460)
        .task { await prepare() }
        .task(id: planKey) { await check() }
    }

    private var isConfig: Bool { if case .config = kind { true } else { false } }

    private var title: String {
        switch kind {
        case .settings(let member): String(localized: "Settings of \(member.host)")
        case .add: String(localized: "Add a Member")
        case .remove(let member): String(localized: "Remove \(member.host)")
        case .config: String(localized: "Edit the Configuration of \(state.replicaSet?.name ?? "")")
        case .featureCompatibility: String(localized: "Feature Compatibility Version")
        case .writeConcern: String(localized: "Default Write Concern")
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch kind {
        case .settings, .featureCompatibility, .writeConcern: "Apply"
        case .add: "Add"
        case .remove: "Remove"
        case .config: force ? "Apply with Force" : "Apply"
        }
    }

    private var usesPlan: Bool {
        switch kind {
        case .settings, .add, .remove, .config: true
        case .featureCompatibility, .writeConcern: false
        }
    }

    // MARK: Fields

    @ViewBuilder private var form: some View {
        switch kind {
        case .settings:
            memberFields(showsHidden: true)
        case .add:
            Form {
                TextField("Host", text: $host, prompt: Text(verbatim: "db4.example.net:27017"))
                Picker("Kind", selection: $memberKind) {
                    Text("Regular").tag(MongoReplication.NewMember.Kind.member)
                    Text("Hidden").tag(MongoReplication.NewMember.Kind.hidden)
                    Text("Arbiter").tag(MongoReplication.NewMember.Kind.arbiter)
                }
                .pickerStyle(.segmented)
            }
            .formStyle(.columns)
            caption(memberKind == .arbiter ? "An arbiter votes but holds no data and is never elected."
                    : memberKind == .hidden ? "A hidden member copies the data but serves no reads and is never elected: for backups and reports."
                    : "The mongod must be started with the set's name (--replSet) and reach the others; it copies the data first, then serves.")
            if memberKind != .arbiter { memberFields(showsHidden: false) }
        case .remove(let member):
            Text("\(member.host) leaves the configuration; the mongod keeps running and its data stays where it is.")
                .fixedSize(horizontal: false, vertical: true)
        case .config:
            TextEditor(text: $configText)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 300)
                .scrollContentBackground(.hidden)
                .background(StudioColor.ground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioColor.hairline))
            Toggle("Force, on the member this page talks to", isOn: $force)
                .toggleStyle(.checkbox)
            caption("Force is for a set that has lost its majority and can't elect a primary; it may roll back writes. The version goes up by one when applied.")
        case .featureCompatibility:
            let choices = MongoReplication.featureCompatibilityChoices(serverVersion: serverVersion)
            Picker("Version", selection: $version) {
                ForEach(choices, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            caption("Now \(state.replicaSet?.featureCompatibility ?? "?"). The lower version turns off what the newer one brought, so the members can go back to the older mongod; raise it once every member runs the new one.")
        case .writeConcern:
            Form {
                TextField("Acknowledged by", text: $w, prompt: Text(verbatim: "majority"))
                Toggle("Written to the journal", isOn: $journal).toggleStyle(.checkbox)
                TextField("Give up after, ms", text: $timeout, prompt: Text("no limit"))
            }
            .formStyle(.columns)
            caption("What a write gets when it names no write concern: \"majority\" or a number of members. Now \(MongoReplicaSetPage.concernText(state.replicaSet?.defaultWriteConcern))\(state.replicaSet?.writeConcernSource == "global" ? "" : String(localized: ", MongoDB's own default")).")
        }
    }

    private func memberFields(showsHidden: Bool) -> some View {
        Form {
            TextField("Priority", text: $priority)
                .help("0 to 1000; the highest healthy one tends to be the primary, 0 is never elected")
            Toggle("Votes in elections", isOn: $votes).toggleStyle(.checkbox)
            if showsHidden { Toggle("Hidden", isOn: $hidden).toggleStyle(.checkbox) }
            if showsHidden || memberKind == .hidden {
                TextField("Delay, seconds", text: $delay)
                    .help("A delayed member applies the oplog that much later: a copy of the past to recover from mistakes")
            }
            TextField("Tags", text: $tags, prompt: Text(verbatim: "dc=east, use=reports"))
        }
        .formStyle(.columns)
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// What the checks found: errors stop the change unless forced, warnings only say.
    @ViewBuilder private var checks: some View {
        if let plan {
            VStack(alignment: .leading, spacing: 4) {
                if plan.errors.isEmpty && plan.warnings.isEmpty {
                    Label("Checked: the set keeps a majority and the server will take it.", systemImage: "checkmark.circle")
                        .foregroundStyle(StudioColor.success)
                }
                ForEach(plan.errors, id: \.self) { error in
                    Label { Text(verbatim: error) } icon: { Image(systemName: "xmark.octagon.fill") }.foregroundStyle(StudioColor.failure)
                }
                ForEach(plan.warnings, id: \.self) { warning in
                    Label { Text(verbatim: warning) } icon: { Image(systemName: "exclamationmark.triangle.fill") }.foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Checking and applying

    private func prepare() async {
        switch kind {
        case .settings(let member):
            priority = MongoReplicaSetPage.number(member.priority)
            votes = member.votes > 0
            hidden = member.hidden
            delay = String(member.delay)
            tags = member.tags.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        case .config:
            do {
                configText = BSON.document(try await control.currentConfig()).shell(width: 90)
            } catch {
                problem = error.localizedDescription
            }
        case .featureCompatibility:
            version = state.replicaSet?.featureCompatibility.flatMap { $0.split(separator: " ").first.map(String.init) }
                ?? MongoReplication.featureCompatibilityChoices(serverVersion: serverVersion).first ?? ""
        case .writeConcern:
            let concern = state.replicaSet?.defaultWriteConcern
            w = concern?["w"].map { $0.stringValue ?? $0.int.map(String.init) ?? "majority" } ?? "majority"
            journal = concern?["j"]?.boolValue ?? false
            timeout = concern?["wtimeout"]?.int.map(String.init) ?? ""
        case .add, .remove:
            break
        }
    }

    private var parsedTags: [String: String]? {
        var result: [String: String] = [:]
        for part in tags.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[0].isEmpty else { return nil }
            result[pair[0]] = pair[1]
        }
        return result
    }

    private var fieldProblem: String? {
        switch kind {
        case .add:
            let parts = host.trimmingCharacters(in: .whitespaces).split(separator: ":")
            if parts.count != 2 || Int(parts[1]) == nil { return String(localized: "Type the member's host as host:port.") }
            if memberKind == .arbiter { return nil }
            return memberProblem
        case .settings:
            return memberProblem
        case .config:
            return configText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "Waiting for the configuration…") : nil
        case .remove, .featureCompatibility, .writeConcern:
            return nil
        }
    }

    private var memberProblem: String? {
        guard let value = Double(priority.replacingOccurrences(of: ",", with: ".")), value >= 0, value <= 1000 else { return String(localized: "Priority is a number from 0 to 1000.") }
        if (Int(delay) ?? -1) < 0 { return String(localized: "Delay is a whole number of seconds.") }
        if parsedTags == nil { return String(localized: "Tags are written as name=value, separated by commas.") }
        return value >= 0 ? nil : nil
    }

    private var waiting: String? {
        if let fieldProblem { return fieldProblem }
        switch kind {
        case .featureCompatibility:
            if version.isEmpty { return String(localized: "Choose the version.") }
            if state.replicaSet?.featureCompatibility == version { return String(localized: "It already is \(version).") }
        case .writeConcern:
            let value = w.trimmingCharacters(in: .whitespaces)
            if value.isEmpty || (value != "majority" && Int(value) == nil) { return String(localized: "Type \"majority\" or a number of members.") }
            if !timeout.isEmpty && Int(timeout) == nil { return String(localized: "The time limit is a whole number of milliseconds.") }
        default:
            if usesPlan {
                if plan == nil { return checking ? String(localized: "Checking the change…") : String(localized: "Waiting for the check…") }
                if !(plan?.errors.isEmpty ?? true) && !force { return String(localized: "Fix what's marked red first.") }
            }
        }
        return nil
    }

    private var planKey: String {
        [host, memberKind.rawValue, priority, String(votes), String(hidden), delay, tags, configText].joined(separator: "|")
    }

    private var change: (@Sendable (inout BSON.Document) throws -> Void)? {
        switch kind {
        case .settings(let member):
            guard memberProblem == nil, let value = Double(priority.replacingOccurrences(of: ",", with: ".")) else { return nil }
            return MongoReplication.updating(member.host, .init(priority: value, votes: votes ? 1 : 0, hidden: hidden, delay: Int(delay) ?? 0, tags: parsedTags ?? [:]))
        case .add:
            guard fieldProblem == nil else { return nil }
            var member = MongoReplication.NewMember(host: host.trimmingCharacters(in: .whitespaces), kind: memberKind)
            member.priority = Double(priority.replacingOccurrences(of: ",", with: ".")) ?? 1
            member.votes = votes ? 1 : 0
            member.delay = memberKind == .hidden ? Int(delay) ?? 0 : 0
            member.tags = parsedTags ?? [:]
            return MongoReplication.adding(member)
        case .remove(let member):
            return MongoReplication.removing(member.host)
        default:
            return nil
        }
    }

    private func check() async {
        guard usesPlan, fieldProblem == nil else {
            plan = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        checking = true
        defer { checking = false }
        do {
            if isConfig {
                plan = try await control.plan(text: configText)
            } else if let change {
                plan = try await control.plan(change)
            }
            problem = nil
        } catch is CancellationError {
        } catch {
            plan = nil
            problem = error.localizedDescription
        }
    }

    private func apply() {
        working = true
        problem = nil
        Task {
            do {
                switch kind {
                case .featureCompatibility:
                    try await control.setFeatureCompatibility(version, serverVersion: serverVersion)
                case .writeConcern:
                    try await control.setDefaultWriteConcern(w: w.trimmingCharacters(in: .whitespaces), journal: journal ? true : nil, timeoutMS: Int(timeout))
                default:
                    // Checked again right before, against the set as it is now.
                    let fresh = isConfig ? try await control.plan(text: configText) : try await control.plan(change ?? { _ in })
                    if !fresh.errors.isEmpty && !force {
                        plan = fresh
                        working = false
                        return
                    }
                    try await control.apply(fresh, force: force)
                }
                state.note = String(localized: "Done: \(title)")
                done()
            } catch {
                problem = error.localizedDescription
                working = false
            }
        }
    }
}

extension MongoBrowser {
    /// The server's version once connected: "8.0.4".
    var serverVersion: String? {
        if case .connected(let server) = state { server.version } else { nil }
    }
}
