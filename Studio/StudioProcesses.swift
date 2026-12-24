import Environments
import SwiftUI

/// The programs this AI Studio started — language servers, debuggers, agents' commands — with their child
/// processes, memory and CPU, and a way to stop one left running. Read only while the page shows.
struct StudioProcessesSection: View {
    @State private var rows: [ChannelRegistry.Row] = []

    var body: some View {
        Section {
            if rows.isEmpty {
                Text("No programs started by AI Studio are running.").foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.label).lineLimit(1).truncationMode(.middle)
                        Text("PID \(String(row.pid)) · \(row.descendants) child processes")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(row.residentBytes), countStyle: .memory))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Text(Duration.seconds(row.cpuSeconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
                        .monospacedDigit().foregroundStyle(.secondary)
                        .help("CPU time")
                    Button("Stop") {
                        ChannelRegistry.stop(row.id)
                        Task { await refresh() }
                    }
                }
            }
        } header: {
            Text("Programs started by AI Studio")
        } footer: {
            Text("Stopping one ends it with its child processes. The agent or editor that used it starts it again when needed.")
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func refresh() async {
        rows = await Task.detached(priority: .utility) { ChannelRegistry.snapshot() }.value
    }
}
