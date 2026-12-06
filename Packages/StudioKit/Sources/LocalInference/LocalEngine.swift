import Darwin
import Foundation
import Observation
import Synchronization

/// What the engine runs: a model from Hugging Face (`Qwen/Qwen3-4B`) or a folder on this Mac, how it is quantized,
/// and how much context one request may use.
public struct EngineSettings: Sendable, Equatable, Codable {
    /// A Hugging Face model id or a local model folder.
    public var model: String
    /// `--quant`: a bit width (2…8), a named type such as `q4k`, or nil for the model's own weights.
    public var quantization: String?
    /// Prompt and answer together; nil leaves it to the model. AI Studio keeps conversations within it itself: mistral.rs
    /// 0.9's loader of safetensors models refuses `--max-model-len` ("not supported by this model loader").
    public var contextLength: Int?

    public init(model: String, quantization: String? = "4", contextLength: Int? = nil) {
        self.model = model
        self.quantization = quantization
        self.contextLength = contextLength
    }

    /// Small models that call tools, for the model field's suggestions; the user can type any other.
    public static let suggestedModels = ["Qwen/Qwen3-4B", "Qwen/Qwen3-8B", "Qwen/Qwen3-1.7B", "Qwen/Qwen3-14B"]
}

/// mistral.rs serving one model on this Mac: started when a model is first asked for, on a free port of the
/// loopback address only (it has no authentication of its own), and stopped with AI Studio. Models it downloads
/// stay in AI Studio's folder.
@MainActor
@Observable
public final class LocalEngine {
    public static let shared = LocalEngine()

    public enum State: Equatable, Sendable {
        case stopped
        /// Downloading the model or loading it; the log says which.
        case starting
        case running
        case failed(String)
    }

    public private(set) var state = State.stopped
    /// What it runs, or is starting with.
    public private(set) var settings: EngineSettings?
    public private(set) var baseURL: URL?
    /// The model's id as the server lists it, which requests name.
    public private(set) var servedModel: String?
    /// Its last lines of output, without terminal colours.
    public private(set) var log: [String] = []
    public private(set) var startedAt: Date?

    private var process: Process?
    private var starting: Task<Endpoint, any Error>?

    public struct Endpoint: Sendable, Equatable {
        public let baseURL: URL
        public let model: String
    }

    /// `~/Library/Application Support/AI Studio/models`: the Hugging Face cache the engine downloads models into.
    public nonisolated static var modelsFolder: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/models") }

    public init() {}

    /// The server for `settings`: the running one, or one started (again) with them.
    public func endpoint(for settings: EngineSettings) async throws -> Endpoint {
        if state == .running, self.settings == settings, let baseURL, let servedModel {
            return Endpoint(baseURL: baseURL, model: servedModel)
        }
        if let starting, self.settings == settings, state == .starting {
            return try await starting.value
        }
        stop()
        guard let engine = EngineInstaller.installed() else {
            throw EngineError("mistral.rs isn’t installed: install it in Settings → Providers → On this Mac.")
        }
        let task = Task { try await start(engine.executable, settings) }
        starting = task
        do {
            let endpoint = try await task.value
            return endpoint
        } catch {
            if case .starting = state { state = .failed(error.localizedDescription) }
            throw error
        }
    }

    /// Stops the server; a request after it starts it again.
    public func stop() {
        starting?.cancel()
        starting = nil
        if let process, process.isRunning {
            let pid = process.processIdentifier
            process.terminate()
            // One that doesn't end in 5 s is killed.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            }
        }
        process = nil
        baseURL = nil
        servedModel = nil
        startedAt = nil
        if state != .stopped, !isFailed { state = .stopped }
    }

    private var isFailed: Bool { if case .failed = state { true } else { false } }

    /// The memory the server holds, the model's weights and cache included (Metal's buffers count to it).
    public var memoryFootprint: UInt64? {
        guard let process, process.isRunning else { return nil }
        return Self.footprint(of: process.processIdentifier)
    }

    nonisolated static func footprint(of pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    /// The command line: loopback only, no web UI, models in AI Studio's folder; the context isn't on it (see `contextLength`).
    nonisolated static func arguments(for settings: EngineSettings, port: Int, cache: URL) -> [String] {
        var arguments = ["serve", "--host", "127.0.0.1", "-p", String(port), "--no-ui",
                         "--hf-cache", cache.path(percentEncoded: false), "-m", settings.model]
        if let quantization = settings.quantization, !quantization.isEmpty { arguments += ["--quant", quantization] }
        return arguments
    }

    private func start(_ executable: URL, _ settings: EngineSettings) async throws -> Endpoint {
        self.settings = settings
        state = .starting
        log = []
        let port = try Self.freePort()
        try FileManager.default.createDirectory(at: Self.modelsFolder, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executable
        // A model downloaded into the library runs from there; another the engine downloads into its cache.
        var loaded = settings
        loaded.model = ModelLibrary.resolve(settings.model)
        process.arguments = Self.arguments(for: loaded, port: port, cache: Self.modelsFolder)
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HOME"] = Self.modelsFolder.deletingLastPathComponent().appending(path: "huggingface").path(percentEncoded: false)
        environment["NO_COLOR"] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        let pending = Mutex("")
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            let lines: [String] = pending.withLock { buffer in
                buffer += String(decoding: chunk, as: UTF8.self)
                var parts = buffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
                buffer = parts.removeLast()
                return parts.map(Self.plain).filter { !$0.isEmpty }
            }
            guard !lines.isEmpty else { return }
            Task { @MainActor in self?.append(lines) }
        }
        process.terminationHandler = { [weak self] ended in
            output.fileHandleForReading.readabilityHandler = nil
            let status = ended.terminationStatus
            Task { @MainActor in self?.ended(ended, status: status) }
        }
        try process.run()
        self.process = process
        startedAt = .now
        let base = URL(string: "http://127.0.0.1:\(port)/v1")!
        // Downloading a model can take long; it is ready when it lists the model.
        while true {
            try Task.checkCancellation()
            guard process.isRunning else {
                throw EngineError("mistral.rs stopped while starting: " + (log.suffix(3).joined(separator: " ") .nonEmpty ?? "no output"))
            }
            if let model = await Self.listedModel(at: base) {
                baseURL = base
                servedModel = model
                state = .running
                starting = nil
                return Endpoint(baseURL: base, model: model)
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func append(_ lines: [String]) {
        log.append(contentsOf: lines)
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    private func ended(_ ended: Process, status: Int32) {
        guard ended === process else { return }
        process = nil
        baseURL = nil
        servedModel = nil
        if state == .running || state == .starting {
            let tail = log.suffix(3).joined(separator: " ")
            state = .failed("mistral.rs stopped (\(status))" + (tail.isEmpty ? "." : ": " + tail))
        }
    }

    /// The first model `/v1/models` lists, once the server answers.
    nonisolated static func listedModel(at base: URL) async -> String? {
        var request = URLRequest(url: base.appending(path: "models"))
        request.timeoutInterval = 2
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return firstModel(in: data)
    }

    nonisolated static func firstModel(in data: Data) -> String? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (json?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }.first
    }

    /// A port nothing listens on, from the system.
    nonisolated static func freePort() throws -> Int {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw EngineError("No socket for a free port.") }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw EngineError("No free port on 127.0.0.1.") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// A line without terminal colour codes.
    nonisolated static func plain(_ line: String) -> String {
        line.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "").trimmingCharacters(in: .whitespaces)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
