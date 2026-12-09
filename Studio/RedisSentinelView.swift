import Databases
import StudioArt
import SwiftUI

/// What a Redis Sentinel watches: each master with its replicas and the sentinels voting with this one, and a
/// failover to ask for.
struct RedisSentinelView: View {
    let browser: RedisBrowser
    @State private var asked: String?

    private var writes: Bool { !browser.entry.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Monitored Masters").font(.headline)
                if let sentinel = browser.sentinel { Text(verbatim: "\(sentinel.masters.count)").foregroundStyle(.secondary) }
                Spacer()
                if browser.isReadingSentinel { ProgressView().controlSize(.small) }
                Button {
                    Task { await browser.readSentinel() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Read the sentinel again")
                .accessibilityLabel("Read the sentinel again")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let error = browser.sentinelError {
                        SQLProblem(text: error)
                    }
                    if let sentinel = browser.sentinel {
                        if sentinel.masters.isEmpty {
                            Text("This sentinel watches no masters yet: SENTINEL MONITOR gives it one.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(sentinel.masters) { master in
                            masterView(master)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .task {
            // The sentinel's view changes on its own; read again while the page shows.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await browser.readSentinel()
            }
        }
        .confirmationDialog("Fail over “\(asked ?? "")”?", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } })) {
            Button("Fail Over", role: .destructive) {
                if let asked { browser.failover(asked) }
            }
        } message: {
            Text("The sentinel makes one of its replicas the master without waiting for the other sentinels to agree. Clients that ask the sentinels follow it; the old master becomes a replica when it comes back.")
        }
    }

    private func masterView(_ master: RedisSentinelState.Master) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(master.isDown ? StudioColor.failure : master.isFailingOver ? StudioColor.waiting : StudioColor.success)
                    .frame(width: 8, height: 8)
                Text(verbatim: master.name).font(.headline)
                mono(master.address).foregroundStyle(.secondary)
                Spacer()
                if browser.failingOver == master.name || master.isFailingOver {
                    ProgressView().controlSize(.small)
                    Text("Failing over…").foregroundStyle(.secondary)
                } else if writes {
                    Button("Fail Over…") { asked = master.name }
                        .disabled(master.replicas.isEmpty)
                        .help(master.replicas.isEmpty ? "There is no replica to make the master" : "Make one of the replicas the master")
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                row("State") {
                    Text(state(master)).foregroundStyle(master.isDown ? StudioColor.failure : .primary)
                }
                row("Quorum") {
                    Text("\(master.quorum) of \(master.voters)")
                        .foregroundStyle(master.voters < master.quorum ? StudioColor.failure : .primary)
                        .help("How many sentinels must agree the master is down before a failover starts, of those watching it")
                }
            }
            nodes("Replicas", master.replicas, replicas: true)
            nodes("Other Sentinels", master.sentinels, replicas: false)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(StudioColor.hairline.opacity(0.25)))
    }

    private func state(_ master: RedisSentinelState.Master) -> LocalizedStringKey {
        if master.flags.contains("o_down") { return "Down: the sentinels agree" }
        if master.flags.contains("s_down") { return "Down for this sentinel" }
        if master.flags.contains("disconnected") { return "Not reached" }
        if master.isFailingOver { return "Failing over" }
        return "Up"
    }

    @ViewBuilder private func nodes(_ title: LocalizedStringKey, _ nodes: [RedisSentinelState.Node], replicas: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(verbatim: "\(nodes.count)").foregroundStyle(.secondary)
            }
            if nodes.isEmpty {
                Text(replicas ? "None found: a failover has nothing to promote." : "None: this sentinel votes alone.")
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                    GridRow {
                        header("Address")
                        header("State")
                        if replicas { header("Link"); header("Offset") }
                        header("Last Answer")
                    }
                    ForEach(nodes) { node in
                        GridRow {
                            HStack(spacing: 6) {
                                Circle().fill(node.isDown ? StudioColor.failure : StudioColor.success).frame(width: 6, height: 6)
                                mono(node.address)
                            }
                            Text(verbatim: node.flags.joined(separator: ", ")).foregroundStyle(node.isDown ? StudioColor.failure : .secondary)
                            if replicas {
                                Text(verbatim: node.linkStatus.isEmpty ? "—" : node.linkStatus)
                                    .foregroundStyle(node.linkStatus == "err" ? StudioColor.failure : .primary)
                                mono(node.offset.map { $0.formatted() } ?? "—")
                            }
                            mono(node.lastPing.map { Duration.milliseconds($0).formatted(.units(allowed: [.minutes, .seconds, .milliseconds], width: .narrow, maximumUnitCount: 1)) } ?? "—")
                        }
                    }
                }
            }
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
