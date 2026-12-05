import Foundation
import Updates

/// PlantUML diagrams as SVG, drawn by PlantUML's own native build for Apple silicon — one program, no Java — from
/// its GitHub releases, checked against GitHub's SHA-256 and offered again when a newer one is out. Layouts use
/// Smetana, PlantUML's own port of Graphviz, so nothing else is needed either.
public enum PlantUML {
    public static let fileExtensions: Set<String> = ["puml", "plantuml", "pu", "iuml", "wsd"]
    /// The languages of Markdown code blocks that are diagrams.
    public static let blockLanguages: Set<String> = ["plantuml", "puml", "uml"]

    public static func tool(in folder: URL? = nil) -> ReleaseTool {
        // `v1.2026.10` → `native-plantuml-macos-arm64-1.2026.10.zip`.
        let name: @Sendable (String) -> String = { tag in "native-plantuml-macos-arm64-\(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag).zip" }
        if let folder { return ReleaseTool(repository: "plantuml/plantuml", command: "plantuml", folder: folder, assetName: name) }
        return ReleaseTool(repository: "plantuml/plantuml", command: "plantuml", folder: "tools/plantuml", assetName: name)
    }

    public static func isDiagram(fileName: String) -> Bool {
        fileExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    public struct RenderError: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// The arguments for drawing what comes on standard input as SVG on standard output.
    static let arguments = ["--svg", "--pipe", "--charset", "UTF-8", "-Playout=smetana", "--disable-metadata"]

    /// The source as PlantUML reads it: a block without `@startuml` gets one.
    static func wrapped(_ source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("@start") ? trimmed + "\n" : "@startuml\n\(trimmed)\n@enduml\n"
    }

    /// Each diagram of the source as an `<svg>`; a diagram with mistakes comes as PlantUML's picture of them.
    public static func render(_ source: String, with executable: URL, timeout: Duration = .seconds(30)) async throws -> [String] {
        let output = try await run(executable, input: Data(wrapped(source).utf8), timeout: timeout)
        let svgs = split(String(decoding: output.stdout, as: UTF8.self))
        guard !svgs.isEmpty else {
            let message = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RenderError(message.isEmpty ? "PlantUML drew nothing (exit \(output.status))." : message)
        }
        return svgs
    }

    /// The `<svg>…</svg>` documents in PlantUML's output, without their XML prologues.
    static func split(_ output: String) -> [String] {
        var result: [String] = []
        var rest = output[...]
        while let start = rest.range(of: "<svg"), let end = rest.range(of: "</svg>", range: start.upperBound..<rest.endIndex) {
            result.append(String(rest[start.lowerBound..<end.upperBound]))
            rest = rest[end.upperBound...]
        }
        return result
    }

    /// A Markdown page's diagram blocks drawn in place: `render` gets each block's text and gives its SVG, or nil
    /// to leave the block as code.
    public static func embed(in html: String, render: @Sendable (String) async -> String?) async -> String {
        var page = ""
        var rest = html[...]
        let pattern = /<pre><code class="language-([A-Za-z]+)">/
        while let match = rest.firstMatch(of: pattern) {
            guard let close = rest.range(of: "</code></pre>", range: match.range.upperBound..<rest.endIndex) else { break }
            page += rest[..<match.range.lowerBound]
            let block = rest[match.range.lowerBound..<close.upperBound]
            if blockLanguages.contains(String(match.1).lowercased()),
               let svg = await render(unescape(String(rest[match.range.upperBound..<close.lowerBound]))) {
                page += "<div class=\"diagram\">\(svg)</div>"
            } else {
                page += block
            }
            rest = rest[close.upperBound...]
        }
        return page + rest
    }

    static func unescape(_ html: String) -> String {
        html.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// A page of the diagrams, centred, for a `.puml` file's preview.
    public static func page(_ svgs: [String], title: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>\(MarkdownHTML.escape(title))</title><style>
        :root { color-scheme: light dark; } html { background: transparent; }
        body { margin: 0; padding: 24px; display: flex; flex-direction: column; align-items: center; gap: 32px; }
        .diagram { background: #fff; border-radius: 8px; padding: 12px; max-width: 100%; overflow: auto; }
        .diagram svg { max-width: 100%; height: auto; }
        </style></head><body>\(svgs.map { "<div class=\"diagram\">\($0)</div>" }.joined())</body></html>
        """
    }

    private struct Output: Sendable {
        let stdout: Data
        let stderr: Data
        let status: Int32
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data()
        var stderr = Data()
    }

    private static func run(_ executable: URL, input: Data, timeout: Duration) async throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let box = Box()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            box.lock.withLock { box.stdout.append(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            box.lock.withLock { box.stderr.append(data) }
        }
        let watchdog = Task.detached {
            try? await Task.sleep(for: timeout)
            if process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: RenderError("PlantUML didn’t start: \(error.localizedDescription)"))
                return
            }
            let writer = stdin.fileHandleForWriting
            DispatchQueue.global().async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        // What was left in the pipes after the last notification.
        let tailOut = (try? stdout.fileHandleForReading.readToEnd()) ?? nil
        let tailErr = (try? stderr.fileHandleForReading.readToEnd()) ?? nil
        return box.lock.withLock {
            Output(stdout: box.stdout + (tailOut ?? Data()), stderr: box.stderr + (tailErr ?? Data()), status: status)
        }
    }
}
