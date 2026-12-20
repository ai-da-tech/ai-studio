import BuiltinTools
import Foundation

/// CPU backpropagation in a separate process. Only a verified, complete new file is published.
public enum BlockTraining {
    public static var helper: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/llama-finetune")
    }

    static func corpus(_ jsonl: String) throws -> String {
        struct Row: Decodable {
            struct Message: Decodable { let role, content: String }
            let messages: [Message]
        }
        let decoder = JSONDecoder()
        let rows = try jsonl.split(separator: "\n").map { line in
            let row = try decoder.decode(Row.self, from: Data(line.utf8))
            guard row.messages.last?.role == "assistant", row.messages.contains(where: { $0.role == "user" }),
                  row.messages.allSatisfy({ !$0.content.contains("\0") && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw CocoaError(.fileReadCorruptFile) }
            return row.messages.map { $0.role + ": " + $0.content }.joined(separator: "\n")
        }
        return rows.joined(separator: "\n\n")
    }

    public static func train(model: URL, train: String, destination: URL, epochs: Int,
                             progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try await run(helper, model: model, train: train, destination: destination, epochs: epochs, progress: progress)
    }

    static func run(_ executable: URL, model: URL, train: String, destination: URL, epochs: Int,
                    progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: executable.path) else { throw CocoaError(.executableNotLoadable) }
        let limit = min(1_073_741_824, Int(ProcessInfo.processInfo.physicalMemory / 16))
        guard (1...5).contains(epochs), let bytes = try model.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, bytes <= limit else {
            throw EngineError(String(localized: "The model exceeds the CPU training memory budget."))
        }
        let weights = try TrainingWeights(model, inspectFloatTensors: true)
        guard weights.architecture == "llama", weights.allFloat32, !weights.attention.isEmpty else {
            throw EngineError(String(localized: "Choose a single Llama GGUF with all tensors in F32."))
        }
        let text = try corpus(train)
        guard text.utf8.count >= 512 else { throw EngineError(String(localized: "Add more training text for a 64-token batch.")) }
        let scratch = fm.temporaryDirectory.appending(component: UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let input = scratch.appending(component: "train.txt")
        try text.write(to: input, atomically: true, encoding: .utf8)
        let staging = destination.appending(component: ".training-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let output = staging.appending(component: "model.gguf")
        let args = ["-m", model.path, "-f", input.path, "-c", "64", "-b", "64", "-ub", "64",
                    "--epochs", String(epochs), "-ngl", "0", "-o", output.path]
        let engine = await LocalEngine.llama
        try await engine.acquire()
        let result: ProcessOutput
        do {
            try Task.checkCancellation()
            try await engine.stopForTraining()
            result = try await ProcessRunner.$liveOutput.withValue(progress) {
                try await ProcessRunner.run("/usr/bin/env", ["-i", "PATH=/usr/bin:/bin", executable.path] + args,
                                            in: scratch, timeout: .seconds(21600))
            }
            await engine.release()
        } catch {
            await engine.release()
            throw error
        }
        try Task.checkCancellation()
        guard result.status == 0, !result.timedOut, result.output.contains("train:"),
              !result.output.contains("loss=nan"), !result.output.contains("loss=inf") else {
            throw EngineError(String(localized: "Training failed. Check the log and the amount of training text."))
        }
        let updated = try TrainingWeights(output, inspectFloatTensors: true)
        guard updated.width == weights.width, updated.vocabulary == weights.vocabulary,
              updated.architecture == weights.architecture, updated.allFloat32,
              updated.attention.count == weights.attention.count,
              updated.floatTensors.keys == weights.floatTensors.keys else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        var changed = Set<String>()
        for (name, tensor) in updated.floatTensors {
            try Task.checkCancellation()
            guard let prior = weights.floatTensors[name], prior.dimensions == tensor.dimensions else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try updated.data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                for index in stride(from: tensor.bytes.lowerBound, to: tensor.bytes.upperBound, by: 4) {
                    guard buffer.loadUnaligned(fromByteOffset: index, as: Float.self).isFinite else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
            }
            if updated.data[tensor.bytes] != weights.data[prior.bytes] { changed.insert(name) }
        }
        guard weights.attention.allSatisfy({ changed.contains($0.name) }) else {
            throw EngineError(String(localized: "Training did not update every attention output. No model was saved."))
        }
        try Task.checkCancellation()
        let final = destination.appending(component: "trained-" + UUID().uuidString + ".gguf")
        try fm.moveItem(at: output, to: final)
        return final
    }
}
