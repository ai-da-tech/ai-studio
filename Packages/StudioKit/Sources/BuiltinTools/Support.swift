import AgentKit
import Foundation
import Synchronization

/// JSON Schema for a tool's arguments: an object with the given properties.
func schema(_ properties: [(name: String, type: String, description: String)], required: [String]) -> JSONValue {
    .object([
        "type": .string("object"),
        "properties": .object(Dictionary(uniqueKeysWithValues: properties.map { property in
            (property.name, .object(["type": .string(property.type), "description": .string(property.description)]))
        })),
        "required": .array(required.map(JSONValue.string))
    ])
}

/// Errors a tool reports to the model as a failed result.
struct ToolFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension JSONValue {
    func string(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.isEmpty else { throw ToolFailure("Missing argument: \(key).") }
        return value
    }

    func optionalString(_ key: String) -> String? {
        self[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    func optionalInt(_ key: String) -> Int? {
        self[key]?.numberValue.map(Int.init)
    }
}

/// A path as the model writes it: `~` is the home folder, and a relative path starts there too.
func resolvePath(_ path: String) -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
    return FileManager.default.homeDirectoryForCurrentUser.appending(path: expanded).standardizedFileURL
}

/// Cuts text to a size a model can take, saying so.
package func truncated(_ text: String, limit: Int = 100_000) -> String {
    guard text.utf8.count > limit else { return text }
    let prefix = String(decoding: Data(text.utf8).prefix(limit), as: UTF8.self)
    return prefix + "\n… [cut at \(limit) bytes]"
}

package struct ProcessOutput: Sendable {
    package let status: Int32
    package let output: String
    package let timedOut: Bool
}

/// Runs a program and collects its standard output and error together.
package enum ProcessRunner {
    /// `Process` is not `Sendable`; this box hands it to the timeout task, which only reads and terminates it.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
    }

    /// Where Homebrew and other package managers put command-line tools; apps started from the Dock don't have it.
    /// Language tools installed per user come first: Go's, Cargo's, pip's and .NET's folders in the home folder.
    package static let toolPath: String = {
        let home = NSHomeDirectory()
        let personal = ["go/bin", ".go/bin", ".cargo/bin", ".local/bin", ".dotnet/tools", ".pub-cache/bin"].map { "\(home)/\($0)" }
        return (personal + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
    }()

    package static func run(
        _ executable: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(120),
        limit: Int = 100_000,
        input: Data? = nil
    ) async throws -> ProcessOutput {
        let box = ProcessBox()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        let buffer = Mutex(Data())
        let timedOut = Mutex(false)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            buffer.withLock { data in if data.count < limit { data.append(chunk) } }
        }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                pipe.fileHandleForReading.readabilityHandler = nil
                let rest = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                let data = buffer.withLock { data in
                    if data.count < limit { data.append(rest) }
                    return data
                }
                continuation.resume(returning: ProcessOutput(
                    status: finished.terminationStatus,
                    output: truncated(String(decoding: data, as: UTF8.self), limit: limit),
                    timedOut: timedOut.withLock { $0 }
                ))
            }
            do {
                try process.run()
                if let inputPipe, let input {
                    // What the program reads, then the end of it.
                    try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                    try? inputPipe.fileHandleForWriting.close()
                }
            } catch {
                process.terminationHandler = nil
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
                return
            }
            Task {
                try? await Task.sleep(for: timeout)
                if box.process.isRunning {
                    timedOut.withLock { $0 = true }
                    box.process.terminate()
                }
            }
        }
    }
}
