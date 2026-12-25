import Foundation
import SwiftUI

/// Aggregates only durations. Never retains commands, paths, prompts or tool arguments.
@MainActor
enum StudioDiagnostics {
    static var toolCalls = 0
    static var lastToolMS = 0
    static var slowestToolMS = 0

    static func recordTool(since start: TimeInterval) {
        toolCalls += 1
        lastToolMS = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        slowestToolMS = max(slowestToolMS, lastToolMS)
    }
}

struct DiagnosticsSection: View {
    @State private var monitoring = false
    @State private var report = ""
    @State private var longest = 0
    @State private var stalls = 0
    @State private var delays: [Int] = []
    @State private var copied = false
    @State private var generation = 0

    var body: some View {
        Section {
            Toggle("Monitor responsiveness", isOn: $monitoring)
            if !report.isEmpty {
                Text(verbatim: report).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                HStack {
                    Button(copied ? "Copied" : "Copy report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copied = true
                    }
                    Button("Reset") {
                        longest = 0
                        stalls = 0
                        copied = false
                        report = ""
                        generation += 1
                    }
                }
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Measures main thread delays while this page is open. Reports contain counts and timings only.")
        }
        .task(id: monitoring ? generation : -1) {
            guard monitoring else { return }
            let view = NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView
            let meter = FrameMeter(view: view)
            meter.measuring = true
            defer { meter.stop() }
            longest = 0
            stalls = 0
            delays.removeAll(keepingCapacity: true)
            var tick = 0
            while !Task.isCancelled {
                let start = ProcessInfo.processInfo.systemUptime
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let delay = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000) - 100)
                longest = max(longest, delay)
                if delays.count >= 300 { delays.removeFirst() }
                delays.append(delay)
                if delay >= 100 { stalls += 1 }
                if tick % 10 == 0 {
                    report = snapshot()
                    let counts = meter.counts
                    if counts.samples > 0 {
                        report += "\n\(String(localized: "Late display callbacks"))  \(counts.late) / \(counts.samples)"
                        report += "\n\(String(localized: "Longest display interval"))  \(counts.worstMS) ms"
                    }
                    copied = false
                }
                tick += 1
            }
        }
    }

    private func snapshot() -> String {
        let workspaces = AppDelegate.current?.workspaces.workspaces.values.map { $0 } ?? []
        let sessions = workspaces.flatMap { $0.sessions.values }
        let active = sessions.filter { $0.isRunning }
        let waiting = sessions.count { $0.approval != nil }
        let git = workspaces.map(\.changes)
        let refreshes = git.reduce(0) { $0 + $1.refreshCount }
        let tokens = active.reduce(0) { sum, session in
            guard let usage = session.turns.last?.usage else { return sum }
            return sum + usage.input + usage.output
        }
        var info = mach_task_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
            }
        }
        let memory = status == KERN_SUCCESS ? String(info.resident_size / 1048576) : "—"
        return [
            "\(String(localized: "Memory usage"))  \(memory) MiB",
            "\(String(localized: "Main thread delay")) (max)  \(longest) ms",
            "\(String(localized: "Main thread delay")) (p95)  \(delays.isEmpty ? 0 : delays.sorted()[(delays.count - 1) * 95 / 100]) ms",
            "\(String(localized: "Delays over 100 ms"))  \(stalls)",
            "\(String(localized: "Task sessions"))  \(active.count)",
            "\(String(localized: "No updates for two minutes"))  \(active.count { $0.awaitingProgress })",
            "\(String(localized: "Queued messages and reports"))  \(sessions.reduce(0) { $0 + $1.queueCount })",
            "\(String(localized: "Paused queues"))  \(sessions.count { $0.queuePaused && $0.queueCount > 0 })",
            "\(String(localized: "Pending approvals"))  \(waiting)",
            "\(String(localized: "Active turn tokens"))  \(tokens)",
            "\(String(localized: "Git refreshes"))  \(refreshes)",
            "\(String(localized: "Bridge calls"))  \(StudioDiagnostics.toolCalls)",
            "\(String(localized: "Last and longest call"))  \(StudioDiagnostics.lastToolMS) / \(StudioDiagnostics.slowestToolMS) ms"
        ].joined(separator: "\n")
    }
}

/// Times frames by the window's display link while `measuring`: a frame later than one and a half refresh periods
/// counts as a hitch, its time past the period as lost.
@MainActor final class FrameMeter: NSObject {
    var measuring = false { didSet { if measuring { last = nil; index = 0; started = CACurrentMediaTime() } } }
    private var index = 0
    private var started: CFTimeInterval = 0
    private var lateAt: [String] = []
    private var firstCallbacks: [CFTimeInterval] = []
    private let trace: Bool
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var frames = 0
    private var late = 0
    private var lost: CFTimeInterval = 0
    private var worst: CFTimeInterval = 0
    private var period: CFTimeInterval = 1.0 / 60

    init(view: NSView?, trace: Bool = false) {
        self.trace = trace
        super.init()
        link = view?.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        period = max(link.duration, 1.0 / 240)
        guard measuring else { return }
        defer { last = link.timestamp }
        guard let last else {
            // The first delivery after a toggle has no preceding timestamp in this interval.
            // Measure actual main-thread delivery separately from display-link cadence.
            if trace { firstCallbacks.append(CACurrentMediaTime() - started) }
            return
        }
        let delta = link.timestamp - last
        frames += 1
        worst = max(worst, delta)
        index += 1
        if delta > period * 1.5 {
            if trace && lateAt.count < 200 { lateAt.append(String(format: "#%d@%.0fms:%.0f", index, (link.timestamp - started) * 1000, delta * 1000)) }
            late += 1
            lost += delta - period
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    var counts: (samples: Int, late: Int, worstMS: Int) { (frames, late, Int(worst * 1000)) }

    var summary: String {
        let cadence = String(format: "frames=%d late=%d lost=%.0fms worst=%.1fms period=%.1fms", frames, late, lost * 1000, worst * 1000, period * 1000)
        let delays = firstCallbacks.sorted()
        guard let peak = delays.last else { return cadence }
        let p95 = delays[(delays.count * 95 - 1) / 100]
        let first = String(format: "callbacks=%d firstP95=%.1fms firstMax=%.1fms", delays.count, p95 * 1000, peak * 1000)
        return cadence + " " + first + " " + lateAt.joined(separator: " ")
    }
}
