import AgentKit
import AppKit
import Foundation
import UniformTypeIdentifiers
import Vision

/// Files attached to a task: copied into AI Studio's own folder, one per task, so moving or deleting the original
/// changes nothing. Agents get them in the task's briefing — a text file's text, an image's text read on this Mac
/// (models here take no pictures yet), and on a project on this Mac the copy's path to open.
enum TaskAttachments {
    static func folder(of task: UUID) -> URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/Attachments/\(task.uuidString)", directoryHint: .isDirectory)
    }

    /// The task's files, by name; the hidden text read from images left out.
    static func files(of task: UUID) -> [URL] {
        let folder = folder(of: task)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted().map { folder.appending(path: $0) }
    }

    /// Makes the task's files `wanted`: those from elsewhere are copied in (a name taken gets a number), those of
    /// the task no longer wanted are deleted.
    static func set(_ wanted: [URL], of task: UUID) {
        let folder = folder(of: task)
        let manager = FileManager.default
        let kept = Set(wanted.filter { $0.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL }.map(\.lastPathComponent))
        for file in files(of: task) where !kept.contains(file.lastPathComponent) {
            try? manager.removeItem(at: file)
            try? manager.removeItem(at: sidecar(of: file))
            for copy in agentCopies(of: file) { try? manager.removeItem(at: copy) }
        }
        let incoming = wanted.filter { $0.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL }
        guard !incoming.isEmpty else { return }
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for source in incoming {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let target = free(name: source.lastPathComponent, in: folder)
            guard (try? manager.copyItem(at: source, to: target)) != nil else { continue }
            // Reading a large screenshot's text takes seconds: away from the window, which would stop for them.
            if isImage(target) {
                let sidecar = sidecar(of: target)
                let copies = agentCopies(of: target)
                Task.detached(priority: .utility) {
                    writeScaled(target, to: copies)
                    if let text = recognizedText(in: target), !text.isEmpty {
                        try? text.write(to: sidecar, atomically: true, encoding: .utf8)
                    }
                }
            }
        }
    }

    static func removeAll(of task: UUID) {
        try? FileManager.default.removeItem(at: folder(of: task))
    }

    /// For the briefing: each file with what an agent can take of it. `onThisMac`: the agent can open the copies.
    static func briefing(of task: UUID, onThisMac: Bool) -> String? {
        let files = files(of: task)
        guard !files.isEmpty else { return nil }
        var text = "Files attached to the task — by the user, or pictures from the tracker\(onThisMac ? " (copies on this Mac, to open with your file tools)" : ""):\n"
        var budget = 40_000
        for file in files {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            text += "\n- \(file.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))"
            if onThisMac { text += " — \(forAgent(file).path(percentEncoded: false))" }
            text += "\n"
            if isImage(file) {
                if let read = try? String(contentsOf: sidecar(of: file), encoding: .utf8), budget > 0 {
                    let part = String(read.prefix(min(budget, 8_000)))
                    budget -= part.count
                    text += "  An image; the text on it, read on this Mac:\n" + indented(part) + "\n"
                } else {
                    text += "  An image without text.\n"
                }
            } else if size <= 200_000, let content = try? String(contentsOf: file, encoding: .utf8), budget > 0 {
                let part = String(content.prefix(min(budget, 20_000)))
                budget -= part.count
                text += indented(part) + (part.count < content.count ? "\n  … cut here" : "") + "\n"
            } else {
                text += "  Not text; not given here.\n"
            }
        }
        return text
    }

    /// The text read off an attached picture when it was copied in.
    static func imageText(_ file: URL) -> String? {
        try? String(contentsOf: sidecar(of: file), encoding: .utf8)
    }

    private static func indented(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "  | " + $0 }.joined(separator: "\n")
    }

    /// The file as agents that open files get it: a large picture's copy scaled to what Claude reads, so it isn't
    /// sent at full size and scaled down there; the file itself otherwise.
    static func forAgent(_ file: URL) -> URL {
        agentCopies(of: file).first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } ?? file
    }

    /// Where the scaled copy goes: PNG, or JPEG for a picture too large as PNG — its name says which, as readers
    /// take the type from it.
    private static func agentCopies(of file: URL) -> [URL] {
        ["png", "jpg"].map { file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).agent.\($0)") }
    }

    /// A copy of the picture at most `MessageAttachments.longestSide` on its longer side, when it is larger.
    nonisolated private static func writeScaled(_ file: URL, to copies: [URL]) {
        guard let size = NSImageRep(contentsOf: file).map({ max($0.pixelsWide, $0.pixelsHigh) }),
              size > MessageAttachments.longestSide,
              let image = MessageAttachments.image(file) else { return }
        try? image.data.write(to: image.mediaType == "image/png" ? copies[0] : copies[1], options: .atomic)
    }

    private static func sidecar(of file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).txt")
    }

    private static func isImage(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true
    }

    private static func free(name: String, in folder: URL) -> URL {
        var target = folder.appending(path: name)
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var number = 2
        while FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
            target = folder.appending(path: ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            number += 1
        }
        return target
    }

    /// The text on an image, top to bottom, read with Vision on this Mac.
    nonisolated private static func recognizedText(in file: URL) -> String? {
        guard let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
