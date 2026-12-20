import CryptoKit
import Foundation

/// A manifest of the exact local inputs, including every part of a split GGUF.
public struct ProfileFiles: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let path: String
        public let digest: String
    }

    public let weights: [File]
    public let adapter: File?

    public enum Failure: Error { case changed, incomplete }

    public static func localFile(_ model: String, cache: URL) -> URL? {
        if model.hasPrefix("/") || model.lowercased().hasSuffix(".gguf") {
            return URL(filePath: (model as NSString).expandingTildeInPath)
        }
        let components = model.split(separator: ":", maxSplits: 1)
        guard let repo = components.first else { return nil }
        let names = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard names.count == 2, names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let directory = cache.appending(path: "models--" + names.joined(separator: "--") + "/snapshots")
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return nil }
        var found: URL?
        for case let file as URL in files where file.pathExtension.lowercased() == "gguf" {
            let name = file.lastPathComponent.lowercased()
            if name.contains("mmproj") { continue }
            if let match = name.firstMatch(of: /-([0-9]{5})-of-[0-9]{5}\.gguf$/), match.1 != "00001" { continue }
            if components.count == 2 {
                let stem = name.replacing(/-[0-9]{5}-of-[0-9]{5}\.gguf$/, with: ".gguf")
                guard stem.hasSuffix("-" + components[1].lowercased() + ".gguf") else { continue }
            }
            guard found == nil else { return nil }
            found = file
        }
        return found
    }

    fileprivate static func parts(_ url: URL) throws -> [URL] {
        let name = url.lastPathComponent
        guard let match = name.firstMatch(of: /-([0-9]{5})-of-([0-9]{5})\.gguf$/) else { return [url] }
        guard match.1 == "00001", let count = Int(match.2), count > 0 else { throw Failure.incomplete }
        return (1...count).map { index in
            let part = name.replacingCharacters(in: match.1.startIndex..<match.1.endIndex, with: String(format: "%05d", index))
            return url.deletingLastPathComponent().appending(path: part)
        }
    }

    fileprivate static func fingerprint(_ url: URL) throws -> File {
        let resolved = url.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]
        let before = try resolved.resourceValues(forKeys: keys)
        guard before.isRegularFile == true, let size = before.fileSize, size > 0 else { throw Failure.incomplete }
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes = 0
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            bytes += chunk.count
        }
        let fresh = URL(filePath: url.path(percentEncoded: false)).resolvingSymlinksInPath()
        let after = try fresh.resourceValues(forKeys: keys)
        guard resolved == fresh, bytes == size, after.fileSize == size,
              before.contentModificationDate == after.contentModificationDate,
              before.fileResourceIdentifier?.isEqual(after.fileResourceIdentifier) == true else { throw Failure.changed }
        return File(path: url.path(percentEncoded: false), digest: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    public static func capture(_ settings: EngineSettings, cache: URL = LocalEngine.llamaModelsFolder) async throws -> Self? {
        let job = Task.detached(priority: .utility) { () throws -> Self? in
            guard let url = localFile(settings.model, cache: cache) else { return nil }
            let weights = try parts(url).map(fingerprint)
            let adapter = try settings.adapter.map { try fingerprint(URL(filePath: $0)) }
            return Self(weights: weights, adapter: adapter)
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    public func verifiedSettings(_ settings: EngineSettings) async throws -> EngineSettings {
        guard let first = weights.first else { throw Failure.incomplete }
        var pinned = settings
        pinned.model = first.path
        guard try await Self.capture(pinned) == self else { throw Failure.changed }
        return pinned
    }
}

extension CheckedProfile {
    /// Resolve cache symlinks before copying. Publish a new folder only after checking the copied bytes.
    public func backup(in parent: URL, engine: EngineArchive? = nil) async throws -> Self {
        guard let files, let first = files.weights.first else { throw ProfileFiles.Failure.incomplete }
        let job = Task.detached(priority: .utility) {
            if let engine, engine.release.tag != build { throw ProfileFiles.Failure.changed }
            let manager = FileManager.default
            let token = UUID().uuidString
            let stage = parent.appending(path: ".profile-\(token)")
            let folder = parent.appending(path: "GGUF-\(token)")
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: stage) }
            func copy(_ source: ProfileFiles.File, adapter: Bool) throws -> ProfileFiles.File {
                try Task.checkCancellation()
                let url = URL(filePath: source.path)
                let relative = (adapter ? "adapter/" : "") + url.lastPathComponent
                let target = stage.appending(path: relative)
                let resolved = url.resolvingSymlinksInPath()
                guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ProfileFiles.Failure.incomplete
                }
                try manager.copyItem(at: resolved, to: target)
                guard try ProfileFiles.fingerprint(target).digest == source.digest else { throw ProfileFiles.Failure.changed }
                return ProfileFiles.File(path: folder.appending(path: relative).path(percentEncoded: false), digest: source.digest)
            }
            guard first.path == settings.model, files.adapter?.path == settings.adapter else { throw ProfileFiles.Failure.changed }
            let weights = try files.weights.map { try copy($0, adapter: false) }
            if files.adapter != nil {
                try manager.createDirectory(at: stage.appending(path: "adapter"), withIntermediateDirectories: false)
            }
            let adapter = try files.adapter.map { try copy($0, adapter: true) }
            var local = settings
            local.model = weights[0].path
            local.adapter = adapter?.path
            var saved = Self(settings: local, idleMinutes: idleMinutes, sampling: sampling, build: build, callsTools: callsTools)
            saved.files = ProfileFiles(weights: weights, adapter: adapter)
            let portableWeights = weights.map { ProfileFiles.File(path: URL(filePath: $0.path).lastPathComponent, digest: $0.digest) }
            let portableAdapter = adapter.map { ProfileFiles.File(path: "adapter/" + URL(filePath: $0.path).lastPathComponent, digest: $0.digest) }
            local.model = portableWeights[0].path
            local.adapter = portableAdapter?.path
            var portable = Self(settings: local, idleMinutes: idleMinutes, sampling: sampling, build: build, callsTools: callsTools)
            portable.files = ProfileFiles(weights: portableWeights, adapter: portableAdapter)
            try engine?.bytes.write(to: stage.appending(path: EngineArchive.filename), options: .withoutOverwriting)
            try JSONEncoder().encode(portable).write(to: stage.appending(path: "profile.json"))
            try Task.checkCancellation()
            try manager.moveItem(at: stage, to: folder)
            return saved
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}

extension CheckedProfile {
    /// A movable backup can refer only to ordinary GGUF files below the chosen folder.
    public static func openBackup(in folder: URL) async throws -> Self {
        try await Task.detached(priority: .utility) {
            let root = folder.resolvingSymlinksInPath()
            func regular(_ url: URL) throws -> URL {
                guard url.path == url.resolvingSymlinksInPath().path,
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ProfileFiles.Failure.incomplete
                }
                return url
            }
            let json = try regular(root.appending(path: "profile.json"))
            let handle = try FileHandle(forReadingFrom: json)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 1_048_577), data.count <= 1_048_576 else { throw ProfileFiles.Failure.incomplete }
            let saved = try JSONDecoder().decode(Self.self, from: data)
            guard let files = saved.files, !files.weights.isEmpty, (0...1440).contains(saved.idleMinutes),
                  (1...1_048_576).contains(saved.settings.contextLength ?? EngineSettings.llamaDefaultContext) else {
                throw ProfileFiles.Failure.incomplete
            }
            func local(_ file: ProfileFiles.File, in directory: URL) throws -> ProfileFiles.File {
                let name = URL(filePath: file.path).lastPathComponent
                guard name.lowercased().hasSuffix(".gguf") else { throw ProfileFiles.Failure.incomplete }
                let url = try regular(directory.appending(component: name))
                return ProfileFiles.File(path: url.path(percentEncoded: false), digest: file.digest)
            }
            let weights = try files.weights.map { try local($0, in: root) }
            let expected = try ProfileFiles.parts(URL(filePath: weights[0].path))
            guard expected.map({ $0.path(percentEncoded: false) }) == weights.map(\.path) else {
                throw ProfileFiles.Failure.incomplete
            }
            let adapter = try files.adapter.map { try local($0, in: root.appending(path: "adapter")) }
            var settings = saved.settings
            settings.model = weights[0].path
            settings.adapter = adapter?.path
            var profile = Self(settings: settings, idleMinutes: saved.idleMinutes, sampling: saved.sampling,
                               build: saved.build, callsTools: saved.callsTools)
            profile.files = ProfileFiles(weights: weights, adapter: adapter)
            return profile
        }.value
    }
}
