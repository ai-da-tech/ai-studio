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
    /// A GGUF's quantization, read from its file's name (`Q4_K_M`), when there is one to name.
    public var quantization: String?

    public var revision: String? = nil
    public var localFile: URL? = nil
    public var engineModel: String {
        localFile?.path(percentEncoded: false) ?? quantization.map { "\(id):\($0)" } ?? id
    }
    public var name: String { id.split(separator: "/").last.map(String.init) ?? id }
}

/// The models on this Mac, in `AI Studio/models/gguf`: those downloaded here under `library/<owner>/<name>`, and those
/// the engine downloaded into its cache (`models--owner--name`).
public enum ModelLibrary {
    public static var folder: URL { LocalEngine.llamaModelsFolder.appending(path: "library") }

    public static func folder(for id: String, in library: URL = folder) -> URL { library.appending(path: id) }
    /// Where a download collects its files until all of them are there.
    static func partialFolder(for id: String, in library: URL = folder) -> URL { library.appending(path: id + ".partial") }

    /// Every model there, by name.
    public static func models(in root: URL = LocalEngine.modelsFolder) -> [LocalModel] {
        let files = FileManager.default
        var found: [LocalModel] = []
        let library = root.appending(path: "gguf/library")
        for owner in (try? files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [] {
            for model in (try? files.contentsOfDirectory(at: owner, includingPropertiesForKeys: nil)) ?? [] where model.pathExtension != "partial" {
                let contents = (try? files.contentsOfDirectory(at: model, includingPropertiesForKeys: nil)) ?? []
                guard let file = contents.first(where: { $0.pathExtension.lowercased() == "gguf" }) else { continue }
                found.append(LocalModel(id: owner.lastPathComponent + "/" + model.lastPathComponent, folder: model,
                                        size: size(of: model), isCached: false,
                                        quantization: ggufQuantization(file.deletingPathExtension().lastPathComponent),
                                        revision: try? String(contentsOf: model.appending(path: ".revision"), encoding: .utf8), localFile: file))
            }
        }
        let downloaded = Set(found.map(\.id))
        // llama.cpp's cache, `gguf/models--owner--repo`: a model once a .gguf file is there, not while it downloads.
        for entry in (try? files.contentsOfDirectory(at: root.appending(path: "gguf"), includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent.hasPrefix("models--") {
            let parts = entry.lastPathComponent.dropFirst("models--".count).components(separatedBy: "--")
            guard parts.count >= 2 else { continue }
            let ggufs = (files.enumerator(at: entry.appending(path: "snapshots"), includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
                .filter { $0.pathExtension == "gguf" }
            guard !downloaded.contains(parts[0] + "/" + parts.dropFirst().joined(separator: "--")), let file = ggufs.first else { continue }
            found.append(LocalModel(id: parts[0] + "/" + parts.dropFirst().joined(separator: "--"), folder: entry, size: size(of: entry), isCached: true,
                                    quantization: ggufQuantization(file.deletingPathExtension().lastPathComponent)))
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

/// How much memory a model needs to run, roughly: its weights on disk, and room for the rest.
public enum MemoryEstimate {
    public enum Fit: Sendable, Equatable { case fits, tight, tooLarge }

    /// GGUF weights are already quantized. Allow additional room for context and buffers.
    public static func bytes(weights: Int64, cache: Int64? = nil) -> Int64 {
        let overhead = max(cache ?? 0, 1_500_000_000)
        return min(max(0, weights), Int64.max - overhead) + overhead
    }

    /// Prefer the usual Q4 variant within the comfortable range, then the largest file in that range.
    public static func recommended(_ files: [HubFile], cache: Int64?, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> HubFile? {
        let eligible = ModelHub.variants(files).filter {
            fit(bytes(weights: $0.size, cache: cache), memory: memory) == .fits
        }
        return eligible.first { $0.path.uppercased().contains("Q4_K_M") } ?? eligible.max { $0.size < $1.size }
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
        public let files: [HubFile]
        public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }

    public private(set) var jobs: [String: Job] = [:]
    /// Bumped when a download ends, so lists of models read the library again.
    public private(set) var finished = 0
    private var tasks: [String: Task<Void, Never>] = [:]
    private var generations: [String: UUID] = [:]

    public init() {}

    public func download(_ id: String, files: [HubFile]) {
        guard tasks[id] == nil else { return }
        let parts = id.components(separatedBy: "/")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              files.count == 1, ModelHub.variants(files) == files else { return }
        let generation = UUID()
        generations[id] = generation
        jobs[id] = Job(id: id, total: files[0].size, done: 0, state: .downloading, files: files)
        // The session hears hundreds of chunks a second; each one shown redrew the whole Models page.
        let gate = ProgressGate(every: .milliseconds(250))
        tasks[id] = Task { [weak self] in
            do {
                try await Self.fetch(id, file: files[0]) { done in
                    guard gate.allows() else { return }
                    Task { @MainActor in if self?.generations[id] == generation { self?.jobs[id]?.done = done } }
                } checking: {
                    Task { @MainActor in if self?.generations[id] == generation { self?.jobs[id]?.state = .checking } }
                }
                self?.finished += 1
                guard self?.generations[id] == generation else { return }
                self?.jobs[id] = nil
            } catch {
                guard self?.generations[id] == generation else { return }
                if error is CancellationError { self?.jobs[id] = nil }
                else { self?.jobs[id]?.state = .failed(error.localizedDescription) }
            }
            self?.generations[id] = nil
            self?.tasks[id] = nil
        }
    }

    /// Stops a download and forgets what it fetched.
    public func cancel(_ id: String) {
        tasks[id]?.cancel()
        tasks[id] = nil
        jobs[id] = nil
        generations[id] = nil
    }

    /// Clears a failed download from the list; what it fetched stays for the next try.
    public func dismiss(_ id: String) {
        if tasks[id] == nil { jobs[id] = nil }
    }

    /// Publish only the selected GGUF after verifying the file.
    nonisolated static func fetch(_ id: String, file: HubFile, into library: URL = ModelLibrary.folder,
                                  progress: @escaping @Sendable (Int64) -> Void,
                                  checking: @escaping @Sendable () -> Void) async throws {
        let manager = FileManager.default
        let volume = try manager.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = volume.volumeAvailableCapacityForImportantUsage, available < file.size {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let downloaded = try await FileDownload.fetch(ModelHub.url(of: file.path, in: id, revision: file.revision), progress: progress)
        defer { try? manager.removeItem(at: downloaded) }
        try Task.checkCancellation()
        if let expected = file.sha256 {
            checking()
            let actual = try await Task.detached { try ModelLibrary.sha256(of: downloaded) }.value
            guard actual == expected else {
                throw HubError(String(localized: "\(file.path) didn't download whole: its SHA-256 isn't the one Hugging Face keeps."))
            }
        }
        let handle = try FileHandle(forReadingFrom: downloaded)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == Data("GGUF".utf8),
              try handle.seekToEnd() == UInt64(file.size) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let partial = ModelLibrary.partialFolder(for: id + "." + UUID().uuidString, in: library)
        defer { try? manager.removeItem(at: partial) }
        try manager.createDirectory(at: partial, withIntermediateDirectories: true)
        if let revision = file.revision {
            try Data(revision.utf8).write(to: partial.appending(path: ".revision"), options: .atomic)
        }
        let manifest = try JSONEncoder().encode(file)
        try manifest.write(to: partial.appending(path: "manifest.json"), options: .atomic)
        try manager.moveItem(at: downloaded, to: partial.appending(path: file.path))
        try Task.checkCancellation()
        try manager.moveItem(at: partial, to: ModelLibrary.folder(for: id, in: library))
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
