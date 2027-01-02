import CryptoKit
import Foundation
import Darwin

/// Only live inspections can construct these handles. No archive bytes or URLs enter JSON.
public struct OCIFile: Sendable {
    public let path: String
    public let manifest: String
    fileprivate let url: URL
    fileprivate let directory: Bool
    fileprivate let blob: String
    fileprivate let digest: String
    fileprivate let size: Int
    fileprivate let member: String

    public func read() async throws -> Data {
        try await OCIIndex.contents(self)
    }
}

enum OCIIndex {
    typealias Report = (rows: [String], incomplete: Bool, files: [OCIFile])

    static func contents(_ file: OCIFile) async throws -> Data {
        try Task.checkCancellation()
        let archive: Data
        if file.directory {
            let root = open(file.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw CocoaError(.fileReadNoPermission) }
            defer { close(root) }
            archive = try localMember(file.blob, root: root, limit: file.size)
        } else {
            let result = try await ProcessRunner.run("/usr/bin/tar", ["-xOf", file.url.path, "--", file.blob],
                timeout: .seconds(5), limit: file.size, retainData: true)
            guard result.status == 0, !result.timedOut, let data = result.completeData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            archive = data
        }
        try Task.checkCancellation()
        guard archive.count == file.size,
              SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined() == file.digest else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let result = try await ProcessRunner.run("/usr/bin/tar", ["-xOf", "-", "--", file.member],
            timeout: .seconds(5), limit: 1_048_576, input: archive, retainData: true)
        try Task.checkCancellation()
        guard result.status == 0, !result.timedOut, let data = result.completeData else {
            throw CocoaError(.fileReadUnknown)
        }
        return data
    }

    private struct Layout: Decodable { let imageLayoutVersion: String }
    private struct Index: Decodable {
        struct Descriptor: Decodable {
            struct Platform: Decodable {
                let os: String
                let architecture: String
                let variant: String?
            }
            let mediaType: String
            let digest: String
            let size: UInt64
            let platform: Platform?
            let annotations: [String: String]?
        }
        let schemaVersion: Int
        let manifests: [Descriptor]
    }

    private struct Manifest: Decodable {
        let schemaVersion: Int
        let layers: [Index.Descriptor]
    }

    // Decode separately so a broken config descriptor cannot hide valid layers.
    private struct ConfigurationReference: Decodable {
        let config: Index.Descriptor?
    }

    private struct ImageConfiguration: Decodable {
        struct Runtime: Decodable {
            let User: String?
            let WorkingDir: String?
            let Env: [String]?
        }
        let os: String
        let architecture: String
        let variant: String?
        let config: Runtime?

        func rows(digest: String) throws -> [String] {
            guard !os.isEmpty, !architecture.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let platform = os + "/" + architecture + (variant.map { "/" + $0 } ?? "")
            var rows = ["  config " + digest + " platform=" + platform.debugDescription]
            if let user = config?.User { rows.append("    user=" + user.debugDescription) }
            if let directory = config?.WorkingDir { rows.append("    workingDir=" + directory.debugDescription) }
            if let env = config?.Env { rows.append("    environmentCount=\(env.count)") }
            return rows
        }
    }

    static func directory(_ url: URL) async throws -> ArtifactInspection {
        let root = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(root) }
        guard let report = try await read(url, members: ["oci-layout", "index.json"], root: root) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ArtifactInspection(format: "OCI", groups: [.init(key: "packageMetadata", rows: report.rows)],
                                  incomplete: report.incomplete, ociFiles: report.files)
    }

    private static func localMember(_ path: String, root: Int32, limit: Int) throws -> Data {
        // Only fixed metadata names and validated SHA-256 paths reach this call.
        let fd = openat(root, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= limit, let data = try file.read(upToCount: limit + 1),
              data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    static func read(_ url: URL, members: [Substring]) async throws -> Report? {
        try await read(url, members: members, root: nil)
    }

    private static func read(_ url: URL, members: [Substring], root: Int32?) async throws -> Report? {
        let layouts = members.filter { $0 == "oci-layout" || $0 == "./oci-layout" }
        guard !layouts.isEmpty else { return nil }
        let indexes = members.filter { $0 == "index.json" || $0 == "./index.json" }
        guard layouts.count == 1, indexes.count == 1 else { throw CocoaError(.fileReadCorruptFile) }

        let deadline = ContinuousClock.now + .seconds(20)
        func member(_ path: Substring, limit: Int = 1_048_576) async throws -> Data {
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw CocoaError(.fileReadUnknown) }
            if let root { return try localMember(String(path), root: root, limit: limit) }
            let result = try await ProcessRunner.run("/usr/bin/tar", ["-xOf", url.path, String(path)],
                                                     timeout: min(left, .seconds(5)), limit: limit, retainData: true)
            guard result.status == 0, !result.timedOut, let data = result.completeData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }
        let layout = try await member(layouts[0])
        try Task.checkCancellation()
        let index = try await member(indexes[0])
        var output = try rows(layout: layout, index: index)
        let document = try JSONDecoder().decode(Index.self, from: index)
        let blobs = members.filter { $0.hasPrefix("blobs/") || $0.hasPrefix("./blobs/") }
        guard root != nil || !blobs.isEmpty else { return (output, false, []) }
        let prefixedBlobs = Set(blobs.filter { $0.hasPrefix("./") }.map(String.init))
        var files: [OCIFile] = []
        var contentReads = 8
        var remaining = 16_777_216, requests = 16, lines = 5000, incomplete = false
        func blob(_ descriptor: Index.Descriptor, limit: Int) async throws -> Data {
            let hash = descriptor.digest.dropFirst(7)
            guard descriptor.digest.hasPrefix("sha256:"), hash.utf8.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  descriptor.size <= UInt64(min(limit, remaining)), requests > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            requests -= 1
            let path = "blobs/sha256/" + hash
            let matches = root == nil ? blobs.filter { $0 == path || $0 == "./" + path } : [path[...]]
            guard matches.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
            let data = try await member(matches[0], limit: min(limit, remaining))
            remaining -= data.count
            guard data.count == descriptor.size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }
        var pending = Array(document.manifests.reversed())
        while let descriptor = pending.popLast() {
            guard requests > 0, lines > 0, ContinuousClock.now < deadline else { incomplete = true; break }
            do {
                let data = try await blob(descriptor, limit: 1_048_576)
                if descriptor.mediaType == "application/vnd.oci.image.index.v1+json" ||
                    descriptor.mediaType == "application/vnd.docker.distribution.manifest.list.v2+json" {
                    let child = try JSONDecoder().decode(Index.self, from: data)
                    guard child.schemaVersion == 2, child.manifests.count <= 5000 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    output.append("index " + descriptor.digest + " manifests=\(child.manifests.count)")
                    lines -= 1
                    var children = [Index.Descriptor]()
                    for entry in child.manifests {
                        guard lines > 0 else { incomplete = true; break }
                        do {
                            output.append("  " + (try descriptorRow(entry)))
                            lines -= 1
                            children.append(entry)
                        } catch {
                            incomplete = true
                        }
                    }
                    pending.append(contentsOf: children.reversed())
                    continue
                }
                let manifest = try JSONDecoder().decode(Manifest.self, from: data)
                guard manifest.schemaVersion == 2, manifest.layers.count <= 5000 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                output.append("manifest " + descriptor.digest + " layers=\(manifest.layers.count)")
                lines -= 1
                do {
                    if let reference = try JSONDecoder().decode(ConfigurationReference.self, from: data).config {
                        let configuration = try await blob(reference, limit: 1_048_576)
                        if ["application/vnd.oci.image.config.v1+json", "application/vnd.docker.container.image.v1+json"]
                            .contains(reference.mediaType) {
                            let image = try JSONDecoder().decode(ImageConfiguration.self, from: configuration)
                            let facts = try image.rows(digest: reference.digest)
                            if facts.count > lines { incomplete = true }
                            output += facts.prefix(lines)
                            lines -= min(lines, facts.count)
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    incomplete = true
                }
                var merged: [String: LayerEntry] = [:]
                var archives: [Int: Data] = [:]
                var completeLayers = true
                for (i, layer) in manifest.layers.enumerated() {
                    guard lines > 0, requests > 0 else { incomplete = true; completeLayers = false; break }
                    output.append("  layer \(i + 1) \(layer.mediaType) \(layer.digest) bytes=\(layer.size)")
                    lines -= 1
                    do {
                        let archive = try await blob(layer, limit: 8_388_608)
                        archives[i + 1] = archive
                        let left = ContinuousClock.now.duration(to: deadline)
                        guard left > .zero else { throw CocoaError(.fileReadUnknown) }
                        let result = try await ProcessRunner.run("/usr/bin/tar", ["-tf", "-"],
                            timeout: min(left, .seconds(5)), limit: 131_072, input: archive, retainData: true)
                        guard result.status == 0, !result.timedOut, let listing = result.completeData,
                              let text = String(data: listing, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
                        let paths = text.split(separator: "\n")
                        if paths.count > lines { incomplete = true; completeLayers = false }
                        // Plain listings preserve paths independently of verbose link annotations.
                        var verboseRows: [Substring] = []
                        var modes: [String]?
                        if !paths.isEmpty, paths.count <= lines {
                            let budget = ContinuousClock.now.duration(to: deadline)
                            if budget > .zero,
                               let verbose = try? await ProcessRunner.run("/usr/bin/tar", ["-tvf", "-"],
                                   timeout: min(budget, .seconds(5)), limit: 1_048_576, input: archive, retainData: true),
                               verbose.status == 0, !verbose.timedOut, let data = verbose.completeData,
                               let listing = String(data: data, encoding: .utf8) {
                                modes = layerModes(listing, count: paths.count)
                                if modes != nil { verboseRows = listing.split(separator: "\n") }
                            }
                            try Task.checkCancellation()
                            if modes == nil { incomplete = true }
                        }
                        var entries: [LayerEntry] = []
                        for (index, path) in paths.prefix(lines).enumerated() {
                            let mode = modes?[index]
                            var target: String?
                            if mode?.first == "l" || mode?.first == "h" {
                                target = linkTarget(verboseRows[index], path: path, symbolic: mode?.first == "l")
                                if target == nil { incomplete = true }
                            }
                            var entry = LayerEntry(layer: i + 1, mode: mode, target: target)
                            if mode?.first == "-" { entry.member = String(path) }
                            entries.append(entry)
                            output.append("    " + path.debugDescription + entry.details)
                        }
                        if completeLayers {
                            completeLayers = applyLayer(paths, entries: entries, to: &merged)
                            if !completeLayers { incomplete = true }
                        }
                        lines -= min(lines, paths.count)
                    } catch {
                        try Task.checkCancellation()
                        incomplete = true
                        completeLayers = false
                    }
                }
                if completeLayers, !manifest.layers.isEmpty {
                    if merged.count + 1 <= lines {
                        output.append("  merged paths=\(merged.count)")
                        for (path, entry) in merged.sorted(by: { $0.key < $1.key }) {
                            output.append("    " + path.debugDescription + entry.details + " layer=\(entry.layer)")
                        }
                        lines -= merged.count + 1
                        for path in merged.keys.sorted() {
                            guard let entry = merged[path] else { continue }
                            let destination = entry.target == nil ? nil : resolve(path, in: merged)
                            if lines > 0, let destination {
                                output.append("    resolved " + path.debugDescription + " -> " + destination.debugDescription)
                                lines -= 1
                            }
                            guard let source = entry.contentSource ?? destination.flatMap({ merged[$0]?.contentSource }),
                                  let archive = archives[source.layer],
                                  !source.member.contains(where: { "*?[]".contains($0) }) else { continue }
                            let digest = String(manifest.layers[source.layer - 1].digest.dropFirst(7))
                            let blobPath = "blobs/sha256/" + digest
                            let exact = root == nil && prefixedBlobs.contains("./" + blobPath) ? "./" + blobPath : blobPath
                            files.append(OCIFile(path: path, manifest: descriptor.digest, url: url,
                                                 directory: root != nil, blob: exact, digest: digest,
                                                 size: archive.count, member: source.member))
                            if lines > 0, contentReads > 0, entry.contentSource != nil {
                                contentReads -= 1
                                if let summary = try await fingerprint(source.member, archive: archive, deadline: deadline) {
                                    output.append("    content " + path.debugDescription + summary)
                                    lines -= 1
                                }
                            }
                        }
                    } else {
                        incomplete = true
                    }
                }
            } catch {
                try Task.checkCancellation()
                incomplete = true
            }
        }
        return (output, incomplete, files)
    }

    static func layerModes(_ listing: String, count: Int) -> [String]? {
        let rows = listing.split(separator: "\n")
        guard rows.count == count else { return nil }
        var modes: [String] = []
        for row in rows {
            let mode = row.prefix(10)
            guard mode.count == 10, row.dropFirst(10).first?.isWhitespace == true ||
                    row.dropFirst(10).first == "+",
                  let kind = mode.first, "-dlbcpsh".contains(kind),
                  zip(mode.dropFirst(), ["r-", "w-", "xsS-", "r-", "w-", "xsS-", "r-", "w-", "xtT-"])
                    .allSatisfy({ $1.contains($0) }) else { return nil }
            modes.append(String(mode))
        }
        return modes
    }

    struct FileSource: Equatable {
        let layer: Int
        let member: String
    }

    struct LayerEntry: Equatable {
        let layer: Int
        let mode: String?
        let target: String?

        var member: String?
        var ambiguous = false
        var hardLinkSource: FileSource?

        var contentSource: FileSource? {
            guard !ambiguous else { return nil }
            if mode?.first == "h" { return hardLinkSource }
            guard mode?.first == "-", let member else { return nil }
            return FileSource(layer: layer, member: member)
        }

        var details: String {
            (mode.map { " mode=" + $0 } ?? "") + (target.map { " target=" + $0.debugDescription } ?? "")
        }
    }

    // Read only to stdout. Never put file contents in exported reports.
    private static func fingerprint(_ name: String, archive: Data, deadline: ContinuousClock.Instant) async throws -> String? {
        try Task.checkCancellation()
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { return nil }
        let result = try? await ProcessRunner.run("/usr/bin/tar", ["-xOf", "-", "--", name],
            timeout: min(left, .seconds(2)), limit: 65_536, input: archive, retainData: true)
        try Task.checkCancellation()
        guard let result, result.status == 0, !result.timedOut, let data = result.completeData else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return " bytes=\(data.count) sha256=" + digest
    }

    static func resolve(_ path: String, in files: [String: LayerEntry]) -> String? {
        var pending = Array(path.split(separator: "/").reversed())
        var parent: [Substring] = []
        var hops = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                guard parent.popLast() != nil else { return nil }
                continue
            }
            guard parent.count < 128 else { return nil }
            let key = (parent + [part]).joined(separator: "/")
            let entry = files[key]
            if let entry, entry.ambiguous { return nil }
            if let entry, let kind = entry.mode?.first, kind == "l" || kind == "h" {
                guard let target = entry.target, hops < 40 else { return nil }
                hops += 1
                if kind == "h" {
                    guard pending.isEmpty, let source = entry.hardLinkSource else { return nil }
                    let original = source.member.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
                    guard files[original]?.contentSource == source else { return nil }
                    return original
                }
                if target.hasPrefix("/") { parent.removeAll() }
                pending.append(contentsOf: target.split(separator: "/").reversed())
                guard pending.count <= 256 else { return nil }
            } else {
                if let entry, !pending.isEmpty, entry.mode?.first != "d" { return nil }
                parent.append(part)
            }
        }
        let key = parent.joined(separator: "/")
        return files[key] == nil ? nil : key
    }

    // Only report unambiguous archive text. Never resolve a target on the host.
    static func linkTarget(_ row: Substring, path: Substring, symbolic: Bool) -> String? {
        let separator = symbolic ? " -> " : " link to "
        let fields = row.components(separatedBy: separator)
        guard fields.count == 2, fields[0].hasSuffix(" " + path),
              !fields[1].isEmpty, !fields[1].contains("\\"), fields[1].utf8.count <= 4096 else { return nil }
        return fields[1]
    }

    // Whiteouts affect only lower layers, regardless of entry order within the tar.
    static func applyLayer(_ paths: [Substring], entries: [LayerEntry], to lower: inout [String: LayerEntry]) -> Bool {
        guard paths.count == entries.count else { return false }
        var additions: [String: LayerEntry] = [:]
        var removed = Set<String>(), opaque = Set<String>()
        for (raw, entry) in zip(paths, entries) {
            let parts = raw.split(separator: "/").filter { $0 != "." }
            guard !raw.hasPrefix("/"), !raw.contains("\\"), !parts.contains(".."),
                  parts.count <= 128, raw.utf8.count <= 4096 else { return false }
            guard let name = parts.last else { continue }
            let parent = parts.dropLast().joined(separator: "/")
            let path = parts.joined(separator: "/")
            if name == ".wh..wh..opq" {
                opaque.insert(parent)
            } else if name.hasPrefix(".wh.") {
                let target = name.dropFirst(4)
                guard !target.isEmpty, target != ".", target != ".." else { return false }
                removed.insert((parent.isEmpty ? "" : parent + "/") + target)
            } else {
                var item = entry
                item.ambiguous = additions[path] != nil
                additions[path] = item
                let directory = entry.mode.map { $0.first == "d" } ?? raw.hasSuffix("/")
                if !directory { removed.insert(path) }
            }
        }
        lower = lower.filter { path, _ in
            var ancestor = ""
            for part in path.split(separator: "/") {
                if opaque.contains(ancestor) { return false }
                if !ancestor.isEmpty { ancestor += "/" }
                ancestor += part
                if removed.contains(ancestor) { return false }
            }
            return true
        }
        lower.merge(additions) { _, newer in newer }
        // Bind once. Whiteouts and replacements in later layers change names, not existing links.
        for (path, entry) in additions where entry.mode?.first == "h" && !entry.ambiguous {
            var current = entry
            for _ in 0..<40 {
                guard let target = current.target, !target.hasPrefix("/") else { break }
                let parts = target.split(separator: "/").filter { $0 != "." }
                guard !parts.contains(".."), parts.count <= 128,
                      let next = lower[parts.joined(separator: "/")], !next.ambiguous else { break }
                if (next.layer != entry.layer || next.mode?.first == "-"), let source = next.contentSource {
                    lower[path]?.hardLinkSource = source
                    break
                }
                guard next.mode?.first == "h", next.layer == entry.layer else { break }
                current = next
            }
        }
        return true
    }

    static func rows(layout: Data, index: Data) throws -> [String] {
        let decoder = JSONDecoder()
        let version = try decoder.decode(Layout.self, from: layout).imageLayoutVersion
        let document = try decoder.decode(Index.self, from: index)
        guard version == "1.0.0", document.schemaVersion == 2, document.manifests.count <= 5000 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var rows = ["imageLayoutVersion = " + version, "manifests = \(document.manifests.count)"]
        for descriptor in document.manifests {
            rows.append(try descriptorRow(descriptor))
        }
        return rows
    }

    private static func descriptorRow(_ descriptor: Index.Descriptor) throws -> String {
        let parts = descriptor.digest.split(separator: ":", omittingEmptySubsequences: false)
        guard !descriptor.mediaType.isEmpty, parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0] != "sha256" || (parts[1].count == 64 && parts[1].allSatisfy({ $0.isHexDigit })) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var row = "\(descriptor.mediaType) \(descriptor.digest) bytes=\(descriptor.size)"
        if let platform = descriptor.platform {
            row += " " + platform.os + "/" + platform.architecture
            if let variant = platform.variant { row += "/" + variant }
        }
        if let ref = descriptor.annotations?["org.opencontainers.image.ref.name"] {
            row += " ref=" + ref.debugDescription
        }
        return row
    }
}
