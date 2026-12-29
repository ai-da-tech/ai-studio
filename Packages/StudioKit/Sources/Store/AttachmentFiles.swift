import Foundation

/// Prepare a complete replacement alongside the task, then exchange directories on the same volume.
public enum AttachmentFiles {
    /// Stage outside the task folder, which can be swapped while the data is written.
    /// Publish on the same actor as replacement so the check and rename cannot be interleaved.
    @concurrent public static func publishPreview(_ data: Data, to target: URL,
                                                 ifCurrent: @MainActor @Sendable () -> Bool) async throws {
        let temporary = target.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".preview-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try await MainActor.run {
            guard ifCurrent() else { return }
            guard rename(temporary.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    public static func replace(in folder: URL, with wanted: [URL], commit: () throws -> Void = {}) throws -> [URL] {
        let manager = FileManager.default
        let existing = manager.fileExists(atPath: folder.path)
        if wanted.isEmpty && !existing { try commit(); return [] }
        let stage = folder.deletingLastPathComponent().appending(path: ".attachments-\(UUID())", directoryHint: .isDirectory)
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        var cleanup = true
        defer { if cleanup { try? manager.removeItem(at: stage) } }
        let local = wanted.filter { $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }
        let kept = Set(local.map(\.lastPathComponent))
        if existing && local.count == wanted.count {
            let names = try manager.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
            if Set(names) == kept { try commit(); return [] }
        }
        for name in kept {
            try manager.copyItem(at: folder.appending(path: name), to: stage.appending(path: name))
            for suffix in [".txt", ".agent.png", ".agent.jpg"] {
                let extra = ".\(name)\(suffix)"
                let source = folder.appending(path: extra)
                if manager.fileExists(atPath: source.path) {
                    try manager.copyItem(at: source, to: stage.appending(path: extra))
                }
            }
        }
        var added: [URL] = []
        for source in wanted where !local.contains(source) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let name = source.lastPathComponent
            var candidate = name.hasPrefix(".") ? "_" + name : name
            let stem = (candidate as NSString).deletingPathExtension
            let ext = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
            var number = 2
            while manager.fileExists(atPath: stage.appending(path: candidate).path) {
                candidate = "\(stem) \(number)\(ext)"
                number += 1
            }
            try manager.copyItem(at: source, to: stage.appending(path: candidate))
            added.append(folder.appending(path: candidate))
        }
        if existing {
            guard renamex_np(stage.path, folder.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try manager.moveItem(at: stage, to: folder)
        }
        // Keep the original directory until the database accepts the change.
        do {
            try commit()
        } catch {
            if existing {
                if renamex_np(stage.path, folder.path, UInt32(RENAME_SWAP)) != 0 {
                    cleanup = false
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: stage.path])
                }
            } else {
                try manager.removeItem(at: folder)
            }
            throw error
        }
        return added
    }
}
