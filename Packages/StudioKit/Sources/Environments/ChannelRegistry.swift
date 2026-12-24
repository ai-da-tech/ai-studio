import Foundation
import Synchronization

/// Only protocol processes launched by this instance. Never store arguments or environment.
public enum ChannelRegistry {
    public struct Row: Identifiable, Sendable {
        public let id: UUID
        public let label: String
        public let pid: Int32
        public let descendants: Int
        public let residentBytes: UInt64
        public let cpuSeconds: Double
    }

    private struct Entry: Sendable {
        let stop: @Sendable () -> Void
        let process: Process
        let label: String
    }
    private static let entries = Mutex<[UUID: Entry]>([:])

    static func register(_ channel: ProcessChannel, process: Process, label: String) {
        entries.withLock { $0[channel.id] = Entry(stop: { [weak channel] in channel?.close() }, process: process, label: label) }
    }
    static func register(_ command: RunningCommand, process: Process, label: String) {
        entries.withLock { $0[command.id] = Entry(stop: { [weak command] in command?.stop() }, process: process, label: label) }
    }
    static func remove(_ id: UUID) {
        entries.withLock { $0[id] = nil }
    }
    public static func stop(_ id: UUID) {
        let stop = entries.withLock { $0[id]?.stop }
        stop?()
    }

    /// proc_taskinfo's CPU times are Mach ticks, not nanoseconds: on Apple silicon a tick is 125/3 ns.
    static let ticksToNanoseconds: Double = {
        var base = mach_timebase_info_data_t()
        guard mach_timebase_info(&base) == KERN_SUCCESS, base.denom != 0 else { return 1 }
        return Double(base.numer) / Double(base.denom)
    }()

    public static func snapshot() -> [Row] {
        let current = entries.withLock { $0 }
        return current.compactMap { id, entry -> Row? in
            guard entry.process.isRunning, ProcessTree.isAlive(entry.process.processIdentifier) else { return nil }
            let pid = entry.process.processIdentifier
            let children = ProcessTree.descendants(of: pid)
            var bytes: UInt64 = 0
            var cpu: Double = 0
            for child in [pid] + children {
                var info = proc_taskinfo()
                let size = Int32(MemoryLayout<proc_taskinfo>.size)
                guard proc_pidinfo(child, PROC_PIDTASKINFO, 0, &info, size) == size else { continue }
                bytes += info.pti_resident_size
                cpu += Double(info.pti_total_user + info.pti_total_system) * ticksToNanoseconds / 1e9
            }
            guard entry.process.isRunning else { return nil }
            return Row(id: id, label: entry.label, pid: pid, descendants: children.count, residentBytes: bytes, cpuSeconds: cpu)
        }.sorted { $0.pid < $1.pid }
    }
}
