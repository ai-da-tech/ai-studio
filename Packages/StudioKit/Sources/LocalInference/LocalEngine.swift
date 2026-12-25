import Darwin
import Foundation
import Observation
import Synchronization

public struct EngineError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A GGUF repository or file and the context available to llama.cpp.
public struct EngineSettings: Sendable, Equatable, Codable {
    public var model: String
    public var contextLength: Int?
    public var adapter: String?

    public static func adapterKey(_ model: String) -> String { "llamaCpp.adapter." + model }

    public init(model: String, contextLength: Int? = nil) {
        self.model = model
        self.contextLength = contextLength
        self.adapter = UserDefaults.standard.string(forKey: Self.adapterKey(model))
    }

    /// GGUF models for llama.cpp: mixtures of experts with about 3B parameters at work per token, fast on a laptop.
    public static let suggestedGGUF = ["ggml-org/gpt-oss-20b-GGUF", "unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:Q4_K_M"]

    /// llama.cpp's context when none is chosen: the model's own can be far more than a laptop's memory holds.
    public static let llamaDefaultContext = 32_768

    /// Keep upgrades local. The old model IDs are incompatible with GGUF.
    public static func migratePreferences(in defaults: UserDefaults, providerKey: String,
                                          inlineProviderKey: String, inlineModelKey: String, provider: String) {
        if defaults.string(forKey: providerKey) == "localEngine" {
            defaults.set(provider, forKey: providerKey)
        }
        if defaults.string(forKey: inlineProviderKey) == "localEngine" {
            defaults.removeObject(forKey: inlineModelKey)
            defaults.set(provider, forKey: inlineProviderKey)
        }
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix("agent.") && key.hasSuffix(".provider") && value as? String == "localEngine" {
            defaults.removeObject(forKey: String(key.dropLast("provider".count)) + "model")
            defaults.set(provider, forKey: key)
        }
    }
}

/// llama.cpp starts on demand on a free loopback port and stops with AI Studio.
@MainActor
@Observable
public final class LocalEngine {
    public static let llama = LocalEngine()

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
    public internal(set) var lastContextTokens: Int?
    public private(set) var offloadSummary: String?

    public struct CPUReading: Sendable {
        let pid: pid_t
        let elapsed: UInt64
        let consumed: UInt64

        public func percent(since previous: Self?) -> Double? {
            guard let previous, previous.pid == pid, previous.elapsed < elapsed,
                  previous.consumed <= consumed else { return nil }
            return 100 * Double(consumed - previous.consumed) / Double(elapsed - previous.elapsed)
        }
    }

    public func cpuReading() -> CPUReading? {
        guard let process, process.isRunning else { return nil }
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return CPUReading(pid: process.processIdentifier, elapsed: mach_absolute_time(),
                          consumed: info.ri_user_time + info.ri_system_time)
    }

    private var process: Process?
    private var starting: Task<Endpoint, any Error>?

    public struct Endpoint: Sendable, Equatable {
        public let baseURL: URL
        public let model: String
    }

    /// `~/Library/Application Support/AI Studio/models`: the Hugging Face cache the engine downloads models into.
    public nonisolated static var modelsFolder: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/models") }

    private let installation: URL?

    public init() { installation = nil }

    /// An isolated installation, so checking a restored build cannot replace the running app's files.
    init(installation: URL) { self.installation = installation }

    private var occupied = false
    public struct PendingSwitch: Identifiable, Sendable {
        public let id: UUID
        public let model: String
    }

    private struct Waiter {
        let id: UUID
        let model: String?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var waiters: [Waiter] = []

    public var pendingSwitches: [PendingSwitch] {
        waiters.compactMap { waiter in
            waiter.model.map { PendingSwitch(id: waiter.id, model: $0) }
        }
    }

    public func cancelSwitch(_ id: UUID) {
        guard waiters.contains(where: { $0.id == id && $0.model != nil }) else { return }
        cancelWaiter(id)
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private var idleStop: Task<Void, Never>?

    // Keep the loaded model alive through the last streamed token.
    func acquire(suggestion: EngineSettings? = nil, switchingTo model: String? = nil) async throws {
        try Task.checkCancellation()
        if let suggestion, occupied || (state == .running && settings != suggestion) {
            throw CancellationError()
        }
        idleStop?.cancel()
        if !occupied { occupied = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append(Waiter(id: id, model: model, continuation: $0)) }
        } onCancel: {
            Task { @MainActor in
                self.cancelWaiter(id)
            }
        }
    }

    func release() {
        if !waiters.isEmpty { waiters.removeFirst().continuation.resume(); return }
        occupied = false
        scheduleIdleStop()
    }

    public func scheduleIdleStop() {
        idleStop?.cancel()
        let minutes = UserDefaults.standard.integer(forKey: "llamaCpp.idleMinutes")
        guard !occupied, state == .running, minutes > 0 else { return }
        idleStop = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(minutes, 1440) * 60)) }
            catch { return }
            if let self, !self.occupied { self.stop() }
        }
    }

    public func endpoint(for settings: EngineSettings, reload: Bool = false, userInitiated: Bool = false) async throws -> Endpoint {
        try await acquire(switchingTo: userInitiated ? settings.model : nil)
        defer { release() }
        return try await load(settings, reload: reload)
    }

    func load(_ settings: EngineSettings, reload: Bool = false) async throws -> Endpoint {
        try Task.checkCancellation()
        if !reload, state == .running, self.settings == settings, let baseURL, let servedModel {
            return Endpoint(baseURL: baseURL, model: servedModel)
        }
        if let starting, self.settings == settings, state == .starting {
            return try await starting.value
        }
        if let adapter = settings.adapter {
            try await AdapterTraining.verifyBinding(settings)
            try await Task.detached {
                try GGUFAdapter.validate(URL(filePath: adapter), model: settings.model)
            }.value
            try Task.checkCancellation()
        }
        stop()
        guard let engine = LlamaInstaller.installed(in: installation) else {
            throw EngineError("llama.cpp isn’t installed: install it in Local Models → Engine.")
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
    /// Called while holding the engine lease. Termination is asynchronous on macOS.
    func stopForTraining() async throws {
        let previous = process
        stop()
        while previous?.isRunning == true {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
    }

    public func stop() {
        lastContextTokens = nil
        offloadSummary = nil
        idleStop?.cancel()
        starting?.cancel()
        starting = nil
        if let process, process.isRunning {
            let pid = process.processIdentifier
            process.terminate()
            // One that doesn't end in 5 s is killed.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { kill(pid, SIGKILL) }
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

    /// llama.cpp's command line: loopback only, no chat app, one slot (one conversation at a time, all the context
    /// for it), the context chosen or 32K, a `.gguf` file by its path and anything else from Hugging Face.
    nonisolated static func llamaArguments(for settings: EngineSettings, port: Int) -> [String] {
        var arguments = ["--host", "127.0.0.1", "--port", String(port), "--no-ui", "-np", "1",
                         "-c", String(settings.contextLength ?? EngineSettings.llamaDefaultContext), "--jinja"]
        if settings.model.hasSuffix(".gguf") || settings.model.hasPrefix("/") {
            arguments += ["-m", (settings.model as NSString).expandingTildeInPath]
        } else {
            arguments += ["-hf", settings.model]
        }
        if let adapter = settings.adapter { arguments += ["--lora", adapter] }
        return arguments
    }

    /// Where llama.cpp keeps the GGUF files it downloads.
    public nonisolated static var llamaModelsFolder: URL { modelsFolder.appending(path: "gguf") }

    func trainingEndpoint(_ settings: EngineSettings, probes: [URL] = []) async throws -> Endpoint {
        guard let engine = LlamaInstaller.installed(in: installation) else {
            throw EngineError(String(localized: "Install llama.cpp in Local Models first."))
        }
        return try await start(engine.executable, settings, embeddings: true, probes: probes)
    }

    private func start(_ executable: URL, _ settings: EngineSettings, embeddings: Bool = false, probes: [URL] = []) async throws -> Endpoint {
        self.settings = settings
        state = .starting
        log = []
        let port = try Self.freePort()
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        try FileManager.default.createDirectory(at: Self.llamaModelsFolder, withIntermediateDirectories: true)
        var arguments = Self.llamaArguments(for: settings, port: port) + (embeddings ? ["--embedding", "--pooling", "none"] : [])
        if !probes.isEmpty {
            arguments += ["--lora", probes.map { $0.path(percentEncoded: false) }.joined(separator: ","), "--lora-init-without-apply"]
        }
        process.arguments = arguments
        environment["LLAMA_CACHE"] = Self.llamaModelsFolder.path(percentEncoded: false)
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
                throw EngineError("llama.cpp stopped while starting: " + (log.suffix(3).joined(separator: " ") .nonEmpty ?? "no output"))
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
        if let offload = lines.last(where: { $0.contains("offloaded") && $0.contains("layers") }) {
            offloadSummary = offload
        }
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
            state = .failed("llama.cpp stopped (\(status))" + (tail.isEmpty ? "." : ": " + tail))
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
