import Foundation
import Synchronization

/// A running simulator's screen as it changes, through AXe's `stream-video`: JPEG frames, each after its length in
/// four bytes, big-endian. For the user to watch what an agent does and take over; the frames go nowhere else.
public final class SimulatorStream: @unchecked Sendable {
    public struct Device: Identifiable, Hashable, Sendable {
        public let udid: String
        public let name: String
        public let runtime: String
        public let isBooted: Bool
        public let deviceType: String
        public var id: String { udid }
    }

    /// The available simulators, running ones first.
    public static func devices() async -> [Device] {
        guard let devices = try? await Simctl.devices() else { return [] }
        let all = devices.map { Device(udid: $0.udid, name: $0.name, runtime: $0.runtime, isBooted: $0.isBooted, deviceType: $0.deviceType) }
        return all.filter(\.isBooted) + all.filter { !$0.isBooted }
    }

    private let process = Process()

    /// Frames from `device` until `stop`, at most `fps` a second.
    public init(axe: URL, udid: String, fps: Int = 15, onFrame: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (String) -> Void) throws {
        process.executableURL = axe
        process.arguments = ["stream-video", "--udid", udid, "--format", "raw", "--fps", String(fps), "--quality", "70"]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let reader = FrameBox()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for frame in reader.append(data) { onFrame(frame) }
        }
        process.terminationHandler = { _ in
            output.fileHandleForReading.readabilityHandler = nil
            let message = String(decoding: (try? errors.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
            onEnd(message.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "Error: ", with: ""))
        }
        try process.run()
    }

    public func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}

private final class FrameBox: Sendable {
    private let reader = Mutex(FrameReader())
    func append(_ data: Data) -> [Data] { reader.withLock { $0.append(data) } }
}

/// Splits AXe's raw stream into frames: a big-endian length, then that many bytes of JPEG.
package struct FrameReader: Sendable {
    private var buffer = Data()

    package init() {}

    package mutating func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer[start + 4..<start + 4 + length]))
            buffer.removeFirst(4 + length)
        }
        return frames
    }
}

/// The user's hands on a simulator, from AI Studio's window: what the tools do for agents, without the gate, since
/// the user does it.
public struct SimulatorHands: Sendable {
    let axe: URL
    let udid: String

    public init(axe: URL, udid: String) {
        self.axe = axe
        self.udid = udid
    }

    @discardableResult
    private func run(_ arguments: [String], input: Data? = nil) async -> String? {
        guard let result = try? await ProcessRunner.run(axe.path(percentEncoded: false), arguments + ["--udid", udid], timeout: .seconds(60), input: input) else {
            return "AXe didn’t run."
        }
        return result.status == 0 ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "Error: ", with: "")
    }

    /// The screen's size in points.
    public func screenSize() async -> CGSize? {
        guard let result = try? await ProcessRunner.run(axe.path(percentEncoded: false), ["--output", "json", "displays", "--udid", udid], timeout: .seconds(30)),
              result.status == 0, let size = try? SimulatorSwipeTool.size(inDisplays: Data(result.output.utf8)) else { return nil }
        return CGSize(width: size.0, height: size.1)
    }

    /// Each returns what went wrong, or nil.
    public func tap(_ point: CGPoint) async -> String? {
        await run(["tap", "-x", SimulatorTapTool.format(point.x.rounded()), "-y", SimulatorTapTool.format(point.y.rounded())])
    }

    public func swipe(from: CGPoint, to: CGPoint) async -> String? {
        let format = SimulatorTapTool.format
        return await run(["swipe", "--start-x", format(from.x.rounded()), "--start-y", format(from.y.rounded()), "--end-x", format(to.x.rounded()), "--end-y", format(to.y.rounded())])
    }

    public func type(_ text: String) async -> String? {
        await run(["type", "--stdin"], input: Data(text.utf8))
    }

    /// `home`, `lock`, `side-button`, `siri`, or a key: `return`, `escape`, `backspace`, `tab`, `space`.
    public func press(_ button: String) async -> String? {
        await run(SimulatorButtonTool.keys[button].map { ["key", $0] } ?? ["button", button])
    }

    public static func boot(_ udid: String) async -> String? {
        guard let boot = try? await Simctl.run(["boot", udid], timeout: .seconds(120)) else { return "simctl didn’t run." }
        guard boot.status == 0 else { return boot.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        _ = try? await Simctl.run(["bootstatus", udid], timeout: .seconds(240))
        return nil
    }

    public static func shutDown(_ udid: String) async -> String? {
        guard let result = try? await Simctl.run(["shutdown", udid]) else { return "simctl didn’t run." }
        return result.status == 0 ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
