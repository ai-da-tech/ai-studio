import Databases
import MCPKit
import Observation
import StudioArt
import SwiftUI

/// One Redis of the project through the helper: its keys walked with SCAN, the picked key's value, and a console
/// as in redis-cli.
@MainActor
@Observable
final class RedisBrowser {
    enum State { case connecting, connected(String), failed(String) }

    struct Said: Identifiable {
        let id = UUID()
        let command: String
        let reply: String
        let failed: Bool
    }

    let entry: ProjectMCP.HelperConnection
    private(set) var state = State.connecting
    private(set) var session: RedisSession?
    private(set) var info: RedisSession.Info?
    /// The Overview page's numbers and charts, kept while the user goes elsewhere.
    let server = DatabaseOverviewState()
    var pattern = "*"
    private(set) var keys: [RedisSession.Key] = []
    /// Where SCAN goes on; "0" once every key has been seen.
    private(set) var cursor = "0"
    private(set) var isScanning = false
    private(set) var scanError: String?
    var picked: String?
    private(set) var value: RedisSession.Value?
    private(set) var valueError: String?
    var line = ""
    private(set) var said: [Said] = []
    private var reading: Task<Void, Never>?
    /// A sentinel's masters, read instead of keys.
    private(set) var isSentinel = false
    private(set) var sentinel: RedisSentinelState?
    private(set) var sentinelError: String?
    private(set) var isReadingSentinel = false
    /// The master a failover was asked for, until the sentinel's answer.
    private(set) var failingOver: String?

    init(_ entry: ProjectMCP.HelperConnection) {
        self.entry = entry
    }

    var name: String { entry.name }

    func connect() async {
        state = .connecting
        do {
            let session = RedisSession()
            self.session = session
            let version = try await session.connect(entry.connection)
            isSentinel = await session.isSentinel
            state = .connected(version)
            if isSentinel {
                await readSentinel()
            } else {
                    info = try? await session.info()
                    await scan()
                }
            } catch {
                await session?.close()
                session = nil
                state = .failed(error.localizedDescription)
        }
    }

    func reload() async {
        await session?.close()
        session = nil
        keys = []
        value = nil
        sentinel = nil
        await connect()
    }

    func readSentinel() async {
        guard let session, !isReadingSentinel else { return }
        isReadingSentinel = true
        defer { isReadingSentinel = false }
        do {
            sentinel = try await session.sentinel()
            sentinelError = nil
        } catch {
            sentinelError = error.localizedDescription
        }
    }

    /// SENTINEL FAILOVER: a replica made the master without the other sentinels agreeing; read again as it goes.
    func failover(_ master: String) {
        guard let session else { return }
        failingOver = master
        Task {
            do {
                try await session.sentinelFailover(master)
                sentinelError = nil
            } catch {
                sentinelError = error.localizedDescription
            }
            for _ in 0..<10 {
                await readSentinel()
                if sentinel?.masters.first(where: { $0.name == master })?.isFailingOver != true { break }
                try? await Task.sleep(for: .seconds(1))
            }
            failingOver = nil
        }
    }

    func close() {
        let session = session
        Task { await session?.close() }
    }

    /// From the start, keys matching the pattern: SCAN steps until a page's worth is found.
    func scan() async {
        keys = []
        cursor = "0"
        await more()
    }

    func more(_ wanted: Int = 200) async {
        guard let session, !isScanning else { return }
        isScanning = true
        scanError = nil
        defer { isScanning = false }
        let pattern = pattern.isEmpty ? "*" : pattern
        var found = 0
        var steps = 0
        do {
            // A sparse pattern may take many steps; a few dozen at most for one press.
            repeat {
                let step = try await session.scan(pattern: pattern, cursor: cursor, count: 500)
                keys += step.keys
                found += step.keys.count
                cursor = step.cursor
                steps += 1
            } while cursor != "0" && found < wanted && steps < 50
        } catch {
            scanError = error.localizedDescription
        }
        info = try? await session.info()
    }

    var hasMore: Bool { cursor != "0" }

    func pick(_ key: String?) {
        picked = key
        reading?.cancel()
        value = nil
        valueError = nil
        guard let key, let session else { return }
        reading = Task {
            do {
                let value = try await session.value(of: key)
                if !Task.isCancelled { self.value = value }
            } catch {
                if !Task.isCancelled { valueError = error.localizedDescription }
            }
        }
    }

    func send(_ line: String) {
        guard let session, !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        self.line = ""
        Task {
            do {
                said.append(Said(command: line, reply: try await session.command(line), failed: false))
            } catch {
                said.append(Said(command: line, reply: error.localizedDescription, failed: true))
            }
            // What the command changed shows in the key's value.
            if let picked { pick(picked) }
        }
    }

    func clearConsole() { said = [] }
}

/// A Redis in the sidebar: one row for its keys, with how many and the memory used.
struct RedisSidebarSection: View {
    let browser: RedisBrowser
    /// Whether what is under its header shows; folded with the chevron before its name, as a Mongo connection is.
    @State private var expanded = true

    /// The engine and its version, as the server tells it ("PostgreSQL 16.4"), the engine's name alone until then.
    private var engineVersion: String {
        let title = browser.entry.connection.engine.title
        guard case .connected(let version) = browser.state, !version.isEmpty else { return title }
        return version.localizedCaseInsensitiveContains(title) ? version : "\(title) \(version)"
    }

    var body: some View {
        Section {
            if expanded {
                switch browser.state {
                case .connecting:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Connecting…").foregroundStyle(.secondary)
                    }
                case .failed:
                    EmptyView()
                case .connected:
                    Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                        .tag(DatabaseItem.server(connection: browser.name))
                        .help("The server's numbers, its replication or cluster and the clients busy now")
                    if browser.isSentinel {
                        Label {
                            HStack {
                                Text("Sentinel")
                                Spacer()
                                if let sentinel = browser.sentinel {
                                    Text("\(sentinel.masters.count) masters").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        } icon: {
                            Image(systemName: "eye")
                        }
                        .tag(DatabaseItem.redis(connection: browser.name))
                        .help("The masters this sentinel watches, their replicas and the other sentinels")
                    } else {
                        Label {
                            HStack {
                                Text("Keys")
                                Spacer()
                                if let info = browser.info {
                                    Text(verbatim: "\(info.keys) · \(info.memory)").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        } icon: {
                            Image(systemName: "key")
                        }
                        .tag(DatabaseItem.redis(connection: browser.name))
                        Label("Users", systemImage: "person.2")
                            .tag(DatabaseItem.redisUsers(connection: browser.name))
                            .help("Who may sign in, with which commands, keys and channels, and what was refused (Redis 6 and later)")
                    }
                }
            }
        } header: {
            ConnectionHeader(icon: "memorychip", name: browser.name, details: [engineVersion, browser.entry.connection.place], problem: { if case .failed(let message) = browser.state { message } else { nil } }(), isExpanded: $expanded) {
                Task { await browser.reload() }
            }
            .foldsWithTree($expanded)
        }
    }
}

/// The keys on the left, the picked one's value on the right with the console under it.
struct RedisPage: View {
    @Bindable var browser: RedisBrowser
    @State private var asked: String?

    var body: some View {
        // Split as the other pages are: AppKit's split views gave the keys a sliver of the width, their rows off its edge.
        Group {
            if browser.isSentinel {
                withConsole { RedisSentinelView(browser: browser) }
            } else {
                RememberedSplit(storageKey: "RedisValueShare", minLeading: 240, minTrailing: 320, defaultFraction: 0.7) {
                    keys
                } trailing: {
                    withConsole { RedisValueView(browser: browser) }
                }
            }
        }
        .confirmationDialog("Send a command that may change the data?", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } })) {
            Button("Send to “\(browser.name)”", role: .destructive) {
                if let asked { browser.send(asked) }
            }
        } message: {
            Text("Only commands that read go without asking. This one may write or change the server, with no undo.")
        }
    }

    /// The console under what the page shows.
    private func withConsole<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        RememberedSplit(storageKey: "RedisConsoleShare", minLeading: 160, minTrailing: 90, defaultFraction: 0.3, vertical: true) {
            content()
        } trailing: {
            console
        }
    }

    private var keys: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("Pattern", text: $browser.pattern, prompt: Text(verbatim: "user:*"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { Task { await browser.scan() } }
                    .help("Keys matching this glob pattern, as SCAN MATCH reads it")
                Button {
                    Task { await browser.scan() }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help("Find the keys")
                .accessibilityLabel("Find the keys")
            }
            .controlSize(.small)
            .padding(8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            List(selection: Binding(get: { browser.picked }, set: { browser.pick($0) })) {
                ForEach(browser.keys) { key in
                    HStack(spacing: 6) {
                        RedisTypeTag(type: key.type)
                        Text(verbatim: key.key).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if key.ttl >= 0 {
                            Text(verbatim: Self.ttl(key.ttl)).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .tag(key.key)
                }
                // The next keys as the end comes into view, with no button to press.
                if browser.hasMore {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .onAppear { if !browser.isScanning { Task { await browser.more() } } }
                }
            }
            .listStyle(.plain)
            .overlay {
                if browser.isScanning, browser.keys.isEmpty {
                    ProgressView().controlSize(.small)
                } else if let error = browser.scanError {
                    SQLProblem(text: error)
                } else if browser.keys.isEmpty, case .connected = browser.state {
                    note("No keys match.")
                }
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Text("\(browser.keys.count) keys shown")
                if browser.hasMore { Text("· more") }
                Spacer()
                if browser.isScanning { ProgressView().controlSize(.mini) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
    }

    static func ttl(_ milliseconds: Int) -> String {
        Duration.milliseconds(milliseconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    private var console: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(browser.said) { said in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "> \(said.command)").foregroundStyle(.secondary)
                                Text(verbatim: said.reply)
                                    .foregroundStyle(said.failed ? StudioColor.failure : .primary)
                                    .textSelection(.enabled)
                            }
                            .id(said.id)
                        }
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .onChange(of: browser.said.count) {
                    if let last = browser.said.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack(spacing: 6) {
                Text(verbatim: ">").foregroundStyle(.secondary)
                TextField("Command", text: $browser.line, prompt: Text(verbatim: browser.isSentinel ? "SENTINEL MASTERS" : "HGETALL user:1"))
                    .textFieldStyle(.plain)
                    .onSubmit(send)
                    .accessibilityLabel("Command")
                if !browser.said.isEmpty {
                    Button("Clear") { browser.clearConsole() }
                        .buttonStyle(.borderless)
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(8)
        }
    }

    private func send() {
        let line = browser.line
        if RedisSession.readsOnly(line) { browser.send(line) } else if !line.trimmingCharacters(in: .whitespaces).isEmpty { asked = line }
    }
}

private struct RedisTypeTag: View {
    let type: String

    var body: some View {
        Text(verbatim: type)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 42)
            .padding(.vertical, 1)
            .background(color, in: RoundedRectangle(cornerRadius: 3))
    }

    private var color: Color {
        switch type {
        case "string": Color(red: 0.36, green: 0.55, blue: 0.80)
        case "hash": Color(red: 0.62, green: 0.45, blue: 0.78)
        case "list": Color(red: 0.36, green: 0.66, blue: 0.40)
        case "set": Color(red: 0.85, green: 0.55, blue: 0.25)
        case "zset": Color(red: 0.80, green: 0.38, blue: 0.40)
        case "stream": Color(red: 0.30, green: 0.62, blue: 0.62)
        default: .gray
        }
    }
}

/// The picked key: its type, size and time to live, and its value as its type has it.
private struct RedisValueView: View {
    let browser: RedisBrowser

    var body: some View {
        if let error = browser.valueError {
            SQLProblem(text: error)
        } else if let value = browser.value {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    RedisTypeTag(type: value.type)
                    Text(verbatim: value.key).font(.headline).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Group {
                        if value.type == "string" {
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(value.size), countStyle: .memory))
                        } else {
                            Text("\(value.size) elements")
                        }
                        if value.ttl >= 0 {
                            Text("Expires in \(RedisPage.ttl(value.ttl))")
                        } else {
                            Text("No expiry")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                content(value)
                if value.truncated {
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    Text("The first \(value.pairs?.count ?? value.items?.count ?? 0) are shown; the console reads the rest.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                }
            }
        } else if browser.picked != nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            note("Pick a key to see its value.").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func content(_ value: RedisSession.Value) -> some View {
        if let pairs = value.pairs {
            let columns: [String] = switch value.type {
            case "zset": [String(localized: "Member"), String(localized: "Score")]
            case "stream": [String(localized: "ID"), String(localized: "Fields")]
            default: [String(localized: "Field"), String(localized: "Value")]
            }
            QueryTableView(table: QueryTable(columns: columns, rows: pairs.map { $0.map(Optional.some) }), picked: .constant(nil))
        } else if let items = value.items {
            QueryTableView(table: QueryTable(columns: ["#", String(localized: "Value")], rows: items.enumerated().map { ["\($0.offset)", $0.element] }), picked: .constant(nil))
        } else {
            ScrollView {
                Text(verbatim: Self.pretty(value.text ?? ""))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
    }

    /// JSON laid out, any other text as it is.
    static func pretty(_ text: String) -> String {
        guard let first = text.first, first == "{" || first == "[", let node = JSONNode.parse(text) else { return text }
        return node.pretty()
    }
}
