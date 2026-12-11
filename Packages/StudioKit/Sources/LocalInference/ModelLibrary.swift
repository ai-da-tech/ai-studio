import CryptoKit
import Foundation
import Observation
import Synchronization

/// A model on this Mac: downloaded here, or by the engine into its Hugging Face cache.
public struct LocalModel: Sendable, Hashable, Identifiable {
    /// `owner/name`.
    public let id: String
    public let folder: URL
    public let size: Int64
    /// Downloaded by the engine on a first request, not from the library.
    public let isCached: Bool
    /// The engine that runs it: mistral.rs for safetensors, llama.cpp for GGUF.
    public var engine: EngineKind = .mistralrs
    /// A GGUF's quantization, read from its file's name (`Q4_K_M`), when there is one to name.
    public var quantization: String?

    /// What the provider's model is set to: its id, which the engine runs from the library's folder when it is there
    /// (`ModelLibrary.resolve`) and from its cache otherwise.
    /// A GGUF model is its repository, with its quantization after it when one was downloaded.
    public var engineModel: String { quantization.map { "\(id):\($0)" } ?? id }
    public var name: String { id.split(separator: "/").last.map(String.init) ?? id }
}

/// The models on this Mac, in `AI Studio/models`: those downloaded here under `library/<owner>/<name>`, and those
/// the engine downloaded into its cache (`models--owner--name`).
public enum ModelLibrary {
    public static var folder: URL { LocalEngine.modelsFolder.appending(path: "library") }

    public static func folder(for id: String, in library: URL = folder) -> URL { library.appending(path: id) }
    /// Where a download collects its files until all of them are there.
    static func partialFolder(for id: String, in library: URL = folder) -> URL { library.appending(path: id + ".partial") }

    /// Every model there, by name.
    public static func models(in root: URL = LocalEngine.modelsFolder) -> [LocalModel] {
        let files = FileManager.default
        var found: [LocalModel] = []
        let library = root.appending(path: "library")
        for owner in (try? files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [] where !owner.lastPathComponent.hasPrefix(".") {
            for model in (try? files.contentsOfDirectory(at: owner, includingPropertiesForKeys: nil)) ?? []
            where model.pathExtension != "partial" && files.fileExists(atPath: model.appending(path: "config.json").path(percentEncoded: false)) {
                found.append(LocalModel(id: owner.lastPathComponent + "/" + model.lastPathComponent, folder: model, size: size(of: model), isCached: false))
            }
        }
        // The cache keeps `models--Qwen--Qwen3-4B`; a model with a `/` in its name doesn't exist on Hugging Face.
        for entry in (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where entry.lastPathComponent.hasPrefix("models--") {
            let parts = entry.lastPathComponent.dropFirst("models--".count).components(separatedBy: "--")
            guard parts.count >= 2 else { continue }
            found.append(LocalModel(id: parts[0] + "/" + parts.dropFirst().joined(separator: "--"), folder: entry, size: size(of: entry), isCached: true))
        }
        // llama.cpp's cache, `gguf/models--owner--repo`: a model once a .gguf file is there, not while it downloads.
        for entry in (try? files.contentsOfDirectory(at: root.appending(path: "gguf"), includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent.hasPrefix("models--") {
            let parts = entry.lastPathComponent.dropFirst("models--".count).components(separatedBy: "--")
            guard parts.count >= 2 else { continue }
            let ggufs = (files.enumerator(at: entry.appending(path: "snapshots"), includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
                .filter { $0.pathExtension == "gguf" }
            guard let file = ggufs.first else { continue }
            found.append(LocalModel(id: parts[0] + "/" + parts.dropFirst().joined(separator: "--"), folder: entry, size: size(of: entry), isCached: true,
                                    engine: .llamacpp, quantization: ggufQuantization(file.deletingPathExtension().lastPathComponent)))
        }
        return found.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// `Q4_K_M` from `MiniCPM5-15B-A2.5B-Q4_K_M`; nil when the name ends otherwise (`gpt-oss-20b-MXFP4`), the
    /// repository's one file.
    static func ggufQuantization(_ name: String) -> String? {
        guard let last = name.split(separator: "-").last.map(String.init) else { return nil }
        let upper = last.uppercased()
        return (upper.hasPrefix("Q") || upper.hasPrefix("IQ")) && upper.dropFirst(upper.hasPrefix("IQ") ? 2 : 1).first?.isNumber == true ? last : nil
    }

    /// What the engine loads for a model: its folder in the library when it was downloaded there, else as given — a
    /// Hugging Face id it downloads into its cache, or a folder.
    public static func resolve(_ model: String, in library: URL = folder) -> String {
        guard !model.hasPrefix("/"), model.split(separator: "/").count == 2 else { return model }
        let local = library.appending(path: model)
        guard FileManager.default.fileExists(atPath: local.appending(path: "config.json").path(percentEncoded: false)) else { return model }
        let path = local.path(percentEncoded: false)
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    public static func remove(_ model: LocalModel) throws {
        try FileManager.default.removeItem(at: model.folder)
    }

    /// The bytes a folder takes on disk.
    public static func size(of folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    /// The SHA-256 of a file, read a few megabytes at a time.
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// How much memory a model needs to run, roughly: its weights as the engine quantizes them, and room for the rest.
public enum MemoryEstimate {
    public enum Fit: Sendable, Equatable { case fits, tight, tooLarge }

    /// `weights` are bytes of safetensors, taken as 16-bit; `quantization` as the engine's `--quant` (nil: as they are).
    public static func bytes(weights: Int64, quantization: String?) -> Int64 {
        bytes(parameters: weights / 2, quantization: quantization)
    }

    /// For a model of `parameters`, quantized as the engine's `--quant` says (nil: 16-bit as they come).
    public static func bytes(parameters count: Int64, quantization: String?) -> Int64 {
        let parameters = Double(count)
        let perParameter: Double = switch quantization {
        case "2": 0.33
        case "3": 0.45
        case "4": 0.57
        case "5": 0.69
        case "6": 0.82
        case "8": 1.07
        default: 2
        }
        // The cache for the context, the engine and the buffers around them.
        return Int64(parameters * perParameter) + 1_500_000_000
    }

    /// Whether `needed` fits next to everything else in `memory`: GPU memory on Apple silicon is the same memory.
    public static func fit(_ needed: Int64, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Fit {
        let total = Double(memory)
        if Double(needed) <= total * 0.6 { return .fits }
        if Double(needed) <= total * 0.8 { return .tight }
        return .tooLarge
    }
}

/// Models downloading into the library: a file at a time, each large one checked against the SHA-256 Hugging Face
/// keeps for it, collected in a folder of their own and moved into place once all are there. Files already there
/// from a download that stopped are kept.
@MainActor
@Observable
public final class ModelDownloads {
    public static let shared = ModelDownloads()

    public enum State: Equatable, Sendable {
        case downloading
        case checking
        case failed(String)
    }

    public struct Job: Equatable, Sendable {
        public let id: String
        public let total: Int64
        public var done: Int64
        public var state: State
        public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }

    public private(set) var jobs: [String: Job] = [:]
    /// Bumped when a download ends, so lists of models read the library again.
    public private(set) var finished = 0
    private var tasks: [String: Task<Void, Never>] = [:]

    public init() {}

    public func download(_ id: String, files: [HubFile]) {
        guard tasks[id] == nil else { return }
        let needed = ModelHub.needed(files)
        jobs[id] = Job(id: id, total: needed.reduce(0) { $0 + $1.size }, done: 0, state: .downloading)
        guard !needed.isEmpty else {
            jobs[id]?.state = .failed(String(localized: "This model has no weights in safetensors, which the engine loads."))
            return
        }
        // The session hears hundreds of chunks a second; each one shown redrew the whole Models page.
        let gate = ProgressGate(every: .milliseconds(250))
        tasks[id] = Task { [weak self] in
            do {
                try await Self.fetch(id, files: needed) { done in
                    guard gate.allows() else { return }
                    Task { @MainActor in self?.jobs[id]?.done = done }
                } checking: {
                    Task { @MainActor in self?.jobs[id]?.state = .checking }
                }
                self?.jobs[id] = nil
                self?.finished += 1
            } catch is CancellationError {
                self?.jobs[id] = nil
            } catch {
                self?.jobs[id]?.state = .failed(error.localizedDescription)
            }
            self?.tasks[id] = nil
        }
    }

    /// Stops a download and forgets what it fetched.
    public func cancel(_ id: String) {
        tasks[id]?.cancel()
        tasks[id] = nil
        jobs[id] = nil
        try? FileManager.default.removeItem(at: ModelLibrary.partialFolder(for: id))
    }

    /// Clears a failed download from the list; what it fetched stays for the next try.
    public func dismiss(_ id: String) {
        if tasks[id] == nil { jobs[id] = nil }
    }

    /// Downloads a model's files into `library` (the library's own folder unless given), returning its folder.
    @discardableResult
    nonisolated static func fetch(_ id: String, files: [HubFile], into library: URL = ModelLibrary.folder,
                                  progress: @escaping @Sendable (Int64) -> Void = { _ in },
                                  checking: @escaping @Sendable () -> Void = {}) async throws -> URL {
        let manager = FileManager.default
        let partial = ModelLibrary.partialFolder(for: id, in: library)
        try manager.createDirectory(at: partial, withIntermediateDirectories: true)
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let target = partial.appending(path: file.path)
            let existing = (try? manager.attributesOfItem(atPath: target.path(percentEncoded: false))[.size] as? NSNumber)?.int64Value
            if existing != file.size {
                let base = done
                let downloaded = try await FileDownload.fetch(ModelHub.url(of: file.path, in: id)) { written in progress(base + written) }
                if file.sha256 != nil { checking() }
                if let expected = file.sha256 {
                    let actual = try await Task.detached { try ModelLibrary.sha256(of: downloaded) }.value
                    guard actual == expected else {
                        try? manager.removeItem(at: downloaded)
                        throw HubError(String(localized: "\(file.path) didn't download whole: its SHA-256 isn't the one Hugging Face keeps."))
                    }
                }
                try? manager.removeItem(at: target)
                try manager.moveItem(at: downloaded, to: target)
            }
            done += file.size
            progress(done)
        }
        let folder = ModelLibrary.folder(for: id, in: library)
        try? manager.removeItem(at: folder)
        try manager.moveItem(at: partial, to: folder)
        return folder
    }
}

/// One file downloaded with its progress, through a session of its own whose delegate hears each chunk.
final class FileDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    private let progress: @Sendable (Int64) -> Void
    private let continuation = Mutex<CheckedContinuation<URL, any Error>?>(nil)

    private init(progress: @escaping @Sendable (Int64) -> Void) {
        self.progress = progress
    }

    /// The file, moved out of the session's temporary place before it goes.
    static func fetch(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let download = FileDownload(progress: progress)
        let session = URLSession(configuration: .default, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation.withLock { $0 = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ result: Result<URL, any Error>) {
        continuation.withLock { continuation in
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            finish(.failure(status == 401 || status == 403 ? HubError(String(localized: "Hugging Face shares this model only with those its owner let in."))
                                                         : HubError(String(localized: "Hugging Face answered \(status)."))))
            return
        }
        let kept = FileManager.default.temporaryDirectory.appending(path: "ai-studio-model-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error))
        }
    }
}

/// Lets progress through at most once per interval.
final class ProgressGate: Sendable {
    private let interval: Duration
    private let last = Mutex<ContinuousClock.Instant?>(nil)

    init(every interval: Duration) {
        self.interval = interval
    }

    func allows() -> Bool {
        let now = ContinuousClock.now
        return last.withLock { last in
            if let last, now - last < interval { return false }
            last = now
            return true
        }
    }
}
