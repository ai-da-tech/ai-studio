import AppKit
import Environments
import Observation
import StudioArt
import SwiftUI

/// A running process in the table, with its rates since the reading before.
struct SandboxProcessRow: Identifiable, Equatable {
    var id: Int { pid }
    let pid: Int
    let parent: Int
    let user: String
    let name: String
    let command: String
    /// % of one core.
    let cpu: Double
    let memory: Int64
    let age: Int
    let connections: Int
    /// Bytes through its open connections, and a second since the reading before.
    let sent: Int64
    let received: Int64
    let sentRate: Double
    let receivedRate: Double
    let ports: String
}

/// A Docker Sandbox's processes and traffic, read every few seconds while its page shows: the latest table, and the
/// last minutes of processor, memory and network for the charts.
@MainActor
@Observable
final class SandboxActivityMonitor {
    private(set) var sandbox = ""
    private(set) var rows: [SandboxProcessRow] = []
    private(set) var latest: SandboxActivity?
    private(set) var cpu: [TrendChart.Point] = []
    private(set) var memory: [TrendChart.Point] = []
    private(set) var received: [TrendChart.Point] = []
    private(set) var sent: [TrendChart.Point] = []
    private(set) var error: String?

    static let interval: Duration = .seconds(3)
    /// Five minutes of readings.
    static let kept = 100

    /// Reads `sandbox` until cancelled; another sandbox starts its charts afresh.
    func watch(_ sandbox: String) async {
        if sandbox != self.sandbox {
            self.sandbox = sandbox
            rows = []
            latest = nil
            cpu = []
            memory = []
            received = []
            sent = []
            error = nil
        }
        while !Task.isCancelled {
            await read()
            try? await Task.sleep(for: Self.interval)
        }
    }

    func read() async {
        let name = sandbox
        do {
            let now = try await SandboxActivity.read(name)
            guard !Task.isCancelled, name == sandbox else { return }
            apply(now)
            error = nil
        } catch is CancellationError {
        } catch {
            guard name == sandbox else { return }
            self.error = error.localizedDescription
        }
    }

    /// Stops a process, TERM or KILL, and reads again to show it gone.
    func stop(_ pid: Int, force: Bool) async {
        do {
            try await SandboxActivity.stop(pid, force: force, in: sandbox)
            try? await Task.sleep(for: .milliseconds(400))
            await read()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ now: SandboxActivity) {
        let earlier = latest
        let shares = now.cpu(since: earlier)
        let seconds = earlier.map { now.date.timeIntervalSince($0.date) } ?? 0
        let before = Dictionary((earlier?.processes ?? []).map { ($0.pid, $0) }) { first, _ in first }
        rows = now.processes.map { process in
            // Bytes through connections closed meanwhile are gone from the sum: a fall reads as nothing sent.
            func rate(_ now: Int64, _ then: Int64?) -> Double {
                guard seconds > 0.5, let then else { return 0 }
                return Double(max(0, now - then)) / seconds
            }
            let old = before[process.pid]
            return SandboxProcessRow(pid: process.pid, parent: process.parent, user: process.user, name: process.name, command: process.command,
                                     cpu: shares[process.pid] ?? 0, memory: process.memory, age: process.age, connections: process.connections,
                                     sent: process.sent, received: process.received,
                                     sentRate: rate(process.sent, old?.sent), receivedRate: rate(process.received, old?.received),
                                     ports: process.ports.map(\.label).joined(separator: ", "))
        }
        latest = now
        if let share = now.cpu(sinceSandbox: earlier) { append(&cpu, share) }
        if now.memoryTotal > 0 { append(&memory, Double(now.memoryUsed)) }
        if let rates = now.rates(since: earlier) {
            append(&received, rates.received)
            append(&sent, rates.sent)
        }
    }

    private func append(_ points: inout [TrendChart.Point], _ value: Double) {
        points.append(TrendChart.Point(time: latest?.date ?? Date(), value: value))
        if points.count > Self.kept { points.removeFirst(points.count - Self.kept) }
    }
}

/// Under the Sandboxes page's list, for the sandbox chosen: its processor, memory and traffic over the last minutes,
/// then its processes — what each uses and sends, the ports it listens on, Stop and Force Stop — or its network:
/// requests waiting, the hosts it reached or was refused, its rules (the user, 2026-12-16: "the focus on profiling
/// the network and the processes in the sandbox").
struct SandboxWorkbench: View {
    enum Tab: String, CaseIterable { case processes, network }

    let sandbox: SandboxManager.Sandbox
    @Binding var tab: Tab
    let start: () -> Void
    @State private var monitor = SandboxActivityMonitor()
    @State private var watch = SandboxNetworkWatch()
    @State private var monitoredSandbox: String?
    @State private var diagnostics = false
    @Environment(\.scenePhase) private var scenePhase

    private var activeMonitor: String? {
        tab == .processes && scenePhase == .active ? monitoredSandbox : nil
    }

    var body: some View {
        if sandbox.isRunning {
            VStack(spacing: 0) {
                if tab == .processes {
                    HStack {
                        Toggle("Live process monitoring", isOn: Binding(
                            get: { monitoredSandbox == sandbox.name },
                            set: { monitoredSandbox = $0 ? sandbox.name : nil }
                        )).toggleStyle(.switch)
                        Text("Polling keeps the sandbox running.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Diagnostics", systemImage: "stethoscope") { diagnostics = true }
                            .sheet(isPresented: $diagnostics) { SandboxDiagnosticsSheet(name: sandbox.name) }
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                    if monitoredSandbox == sandbox.name {
                        charts.padding(.horizontal, 16).padding(.bottom, 10)
                    }
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                }
                switch tab {
                case .processes:
                    if monitoredSandbox == sandbox.name {
                        SandboxProcessTable(monitor: monitor, tab: $tab, waiting: watch.approvals.count)
                    } else {
                        tabPicker.padding(.horizontal, 16)
                        ContentUnavailableView("Process monitoring paused", systemImage: "pause.circle")
                    }
                case .network:
                    VStack(alignment: .leading, spacing: 10) {
                        tabPicker
                        SandboxNetworkPanel(sandbox: sandbox.name, watch: watch)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            // Read only while it runs and shows: `sbx exec` would start a stopped one, and keeps it going while read.
            .onDisappear { monitoredSandbox = nil }
            .onChange(of: sandbox.name) { monitoredSandbox = nil; monitor = SandboxActivityMonitor() }
            .task(id: activeMonitor) {
                guard activeMonitor == sandbox.name else { return }
                await monitor.watch(sandbox.name)
            }
            .task(id: sandbox.name) {
                watch.sandbox = sandbox.name
                while !Task.isCancelled {
                    await watch.refresh()
                    try? await Task.sleep(for: SandboxNetworkWatch.interval)
                }
            }
        } else {
            ContentUnavailableView {
                Label("\(sandbox.name) is stopped", systemImage: "pause.circle")
            } description: {
                Text("Start it to watch its processes and network.")
            } actions: {
                Button("Start", action: start)
                    .buttonStyle(.glassProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var tabPicker: some View {
        SandboxWorkbenchTabs(tab: $tab, waiting: watch.approvals.count)
    }

    private var charts: some View {
        HStack(spacing: 10) {
            TrendChart(title: "Processor", series: [.init(name: String(localized: "Busy"), color: StudioColor.accent, points: monitor.cpu)],
                       format: { String(format: $0 < 10 ? "%.1f%%" : "%.0f%%", $0) }, height: 64, timeLabels: 3)
            TrendChart(title: memoryTitle, series: [.init(name: String(localized: "Used"), color: StudioColor.accent, points: monitor.memory)],
                       format: { Int64($0).formatted(.byteCount(style: .memory)) }, height: 64, timeLabels: 3)
            TrendChart(title: "Network", series: [
                .init(name: String(localized: "Received"), color: StudioColor.accent, points: monitor.received),
                .init(name: String(localized: "Sent"), color: Self.sentColor, points: monitor.sent),
            ], format: { Self.rate($0) }, height: 64, timeLabels: 2)
        }
    }

    /// "Memory of 12 GB" once the sandbox said how much it has.
    private var memoryTitle: LocalizedStringKey {
        guard let total = monitor.latest?.memoryTotal, total > 0 else { return "Memory" }
        return "Memory of \(total.formatted(.byteCount(style: .memory)))"
    }

    /// Orange beside the accent's blue: told apart with any colour vision, in both modes (checked 2026-12-16).
    static let sentColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0xE7 / 255, green: 0x66 / 255, blue: 0x24 / 255, alpha: 1)
            : NSColor(srgbRed: 0xE0 / 255, green: 0x62 / 255, blue: 0x1E / 255, alpha: 1)
    })

    /// "180 kB/s"; under a kilobyte "32 B/s", which fits its column where "32 bytes/s" didn't.
    static func rate(_ bytes: Double) -> String {
        bytes < 1000 ? "\(Int(bytes)) B/s" : "\(Int64(bytes).formatted(.byteCount(style: .file)))/s"
    }
}

/// Processes or Network, with the count of requests waiting on the latter.
struct SandboxWorkbenchTabs: View {
    @Binding var tab: SandboxWorkbench.Tab
    let waiting: Int

    var body: some View {
        Picker("Show", selection: $tab) {
            Text("Processes").tag(SandboxWorkbench.Tab.processes)
            Text(waiting > 0 ? "Network (\(waiting) waiting)" : "Network").tag(SandboxWorkbench.Tab.network)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

/// The sandbox's processes, sortable by any column: processor, memory, age, connections, bytes and their rate,
/// ports. A process ends with Stop (TERM) or Force Stop (KILL), asked first.
struct SandboxProcessTable: View {
    let monitor: SandboxActivityMonitor
    @Binding var tab: SandboxWorkbench.Tab
    let waiting: Int
    @State private var order = [KeyPathComparator(\SandboxProcessRow.cpu, order: .reverse)]
    @State private var selection: SandboxProcessRow.ID?
    @State private var filter = ""
    @AppStorage("SandboxProcessesNetworkOnly") private var networkOnly = false
    @State private var stopping: (row: SandboxProcessRow, force: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SandboxWorkbenchTabs(tab: $tab, waiting: waiting)
                Toggle("With network only", isOn: $networkOnly)
                    .toggleStyle(.checkbox)
                    .help("Processes with open connections or listening ports")
                Spacer()
                if let error = monitor.error {
                    Label { Text(verbatim: error).lineLimit(1) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.caption)
                        .foregroundStyle(StudioColor.failure)
                        .help(Text(verbatim: error))
                }
                Text("\(shown.count) processes").font(.caption).foregroundStyle(.secondary)
                TextField("Filter", text: $filter, prompt: Text("Name, command or port"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            table
        }
        .confirmationDialog(stopTitle, isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }), presenting: stopping) { target in
            Button(target.force ? "Force Stop" : "Stop", role: .destructive) {
                Task { await monitor.stop(target.row.pid, force: target.force) }
            }
        } message: { target in
            Text(target.force
                 ? "It ends at once, with no chance to save anything: \(target.row.command)"
                 : "It is asked to finish, as Ctrl-C or a shutdown asks: \(target.row.command)")
        }
    }

    private var stopTitle: String {
        guard let stopping else { return "" }
        return stopping.force ? String(localized: "Force stop \(stopping.row.name) (\(stopping.row.pid))?")
            : String(localized: "Stop \(stopping.row.name) (\(stopping.row.pid))?")
    }

    private var shown: [SandboxProcessRow] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return monitor.rows.filter { row in
            (!networkOnly || row.connections > 0 || !row.ports.isEmpty)
                && (query.isEmpty || row.name.lowercased().contains(query) || row.command.lowercased().contains(query)
                    || row.ports.contains(query) || String(row.pid) == query)
        }
        .sorted(using: order)
    }

    private var table: some View {
        Table(shown, selection: $selection, sortOrder: $order) {
            Group {
                TableColumn("Process", value: \SandboxProcessRow.name) { (row: SandboxProcessRow) in processCell(row) }
                    .width(min: 140, ideal: 180)
                TableColumn("PID", value: \SandboxProcessRow.pid) { (row: SandboxProcessRow) in number(String(row.pid)) }
                    .width(min: 40, ideal: 44)
                TableColumn("User", value: \SandboxProcessRow.user) { (row: SandboxProcessRow) in Text(verbatim: row.user) }
                    .width(min: 40, ideal: 48)
                TableColumn("CPU", value: \SandboxProcessRow.cpu) { (row: SandboxProcessRow) in cpuCell(row.cpu) }
                    .width(min: 46, ideal: 50)
                TableColumn("Memory", value: \SandboxProcessRow.memory) { (row: SandboxProcessRow) in number(row.memory.formatted(.byteCount(style: .memory))) }
                    .width(min: 56, ideal: 64)
                TableColumn("Age", value: \SandboxProcessRow.age) { (row: SandboxProcessRow) in number(Self.age(row.age)) }
                    .width(min: 40, ideal: 48)
            }
            Group {
                TableColumn("Conn.", value: \SandboxProcessRow.connections) { (row: SandboxProcessRow) in number(row.connections == 0 ? nil : String(row.connections)) }
                    .width(min: 36, ideal: 42)
                TableColumn("Down/s", value: \SandboxProcessRow.receivedRate) { (row: SandboxProcessRow) in number(row.receivedRate < 1 ? nil : SandboxWorkbench.rate(row.receivedRate)) }
                    .width(min: 56, ideal: 64)
                TableColumn("Up/s", value: \SandboxProcessRow.sentRate) { (row: SandboxProcessRow) in number(row.sentRate < 1 ? nil : SandboxWorkbench.rate(row.sentRate)) }
                    .width(min: 56, ideal: 64)
                TableColumn("Received", value: \SandboxProcessRow.received) { (row: SandboxProcessRow) in number(row.received == 0 ? nil : row.received.formatted(.byteCount(style: .file))) }
                    .width(min: 56, ideal: 64)
                TableColumn("Sent", value: \SandboxProcessRow.sent) { (row: SandboxProcessRow) in number(row.sent == 0 ? nil : row.sent.formatted(.byteCount(style: .file))) }
                    .width(min: 56, ideal: 64)
                TableColumn("Ports", value: \SandboxProcessRow.ports) { (row: SandboxProcessRow) in Text(verbatim: row.ports).font(.code(-1)) }
                    .width(min: 50, ideal: 64)
            }
        }
        .contextMenu(forSelectionType: SandboxProcessRow.ID.self) { pids in
            if let pid = pids.first, let row = monitor.rows.first(where: { $0.pid == pid }) {
                Button("Stop…") { stopping = (row, false) }
                Button("Force Stop…", role: .destructive) { stopping = (row, true) }
                Divider()
                Button("Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.command, forType: .string)
                }
                Button("Copy PID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(String(row.pid), forType: .string)
                }
            }
        }
        .overlay {
            if monitor.latest == nil, monitor.error == nil {
                ProgressView("Reading the processes…").controlSize(.small)
            } else if monitor.latest != nil, shown.isEmpty {
                Text(networkOnly ? "No process uses the network now." : "No processes match.").foregroundStyle(.secondary)
            }
        }
        .onKeyPress(.delete) {
            guard let pid = selection, let row = monitor.rows.first(where: { $0.pid == pid }) else { return .ignored }
            stopping = (row, false)
            return .handled
        }
    }

    private func processCell(_ row: SandboxProcessRow) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: row.name).font(.code())
            Text(verbatim: row.command).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .help(Text(verbatim: row.command))
    }

    private func cpuCell(_ cpu: Double) -> some View {
        let tint: Color = cpu >= 50 ? StudioColor.failure : cpu >= 1 ? .primary : .secondary
        return Text(verbatim: String(format: "%.1f%%", cpu)).monospacedDigit().foregroundStyle(tint)
    }

    /// A figure, or a dash for none.
    private func number(_ text: String?) -> some View {
        Text(verbatim: text ?? "—").monospacedDigit().foregroundStyle(text == nil ? Color.secondary : Color.primary)
    }

    /// 45s, 12m, 3h 5m, 2d 4h.
    static func age(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "\(seconds)s"
        case ..<3600: "\(seconds / 60)m"
        case ..<86_400: "\(seconds / 3600)h \(seconds % 3600 / 60)m"
        default: "\(seconds / 86_400)d \(seconds % 86_400 / 3600)h"
        }
    }
}

private struct SandboxDiagnosticsSheet: View {
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var report: SandboxDiagnostics?
    @State private var failure: String?
    @State private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Diagnostics", systemImage: "stethoscope").font(.headline)
                Text(verbatim: name).foregroundStyle(.secondary)
                Spacer()
                Button("Check again") { refresh = UUID() }.disabled(report == nil && failure == nil)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let report {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        resource("Available memory", report.memory)
                        resource("Free space in sandbox", report.disk)
                        resource("Free space on Docker volume", report.dockerDisk)
                        Divider()
                        LabeledContent("Docker Engine", value: report.engine ?? String(localized: "Unavailable"))
                        LabeledContent("Docker Compose", value: report.compose ?? String(localized: "Unavailable"))
                        Divider()
                        Text("Containers and published ports").font(.headline)
                        if !report.listed {
                            Label("Could not list containers. Check the Docker engine.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        } else if report.containers.isEmpty { Text("No containers") }
                        ForEach(report.containers) { item in
                            HStack {
                                if item.attention { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                                Text(verbatim: item.name).bold()
                                Spacer()
                                Text(verbatim: item.status)
                            }
                            if !item.ports.isEmpty { Text(verbatim: item.ports).font(.callout.monospaced()).foregroundStyle(.secondary) }
                            Divider()
                        }
                    }.padding(.trailing, 10).textSelection(.enabled)
                }
            } else if let failure {
                Text(verbatim: failure).foregroundStyle(.red)
            } else { ProgressView() }
            Spacer(minLength: 0)
        }
        .padding(20).frame(minWidth: 540, idealWidth: 650, minHeight: 360, idealHeight: 480)
        .task(id: refresh) {
            report = nil
            failure = nil
            do {
                let snapshot = try await SandboxDiagnostics.read(from: SandboxHost(name: name))
                if !Task.isCancelled { report = snapshot }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func resource(_ label: LocalizedStringKey, _ resource: SandboxDiagnostics.Resource?) -> some View {
        LabeledContent(label) {
            if let resource {
                if resource.low { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Text(verbatim: resource.available.formatted(.byteCount(style: .file)) + " / " + resource.total.formatted(.byteCount(style: .file)))
            } else { Text("Unavailable") }
        }
    }
}
