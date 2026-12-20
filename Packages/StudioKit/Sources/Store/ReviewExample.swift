import Foundation

public struct ReviewHunk: Identifiable, Sendable {
    public let id: Int
    public let path: String
    public let patch: String

    public static func parse(_ diff: String, gitLab: Bool) -> [Self] {
        var result: [Self] = []
        var file = ""
        var chunk: [String] = []
        var boundary = true
        func flush() {
            if !file.isEmpty, chunk.count > 1 {
                result.append(Self(id: result.count, path: file, patch: chunk.joined(separator: "\n")))
            }
            chunk.removeAll(keepingCapacity: true)
        }
        for line in diff.components(separatedBy: "\n") {
            if gitLab && line.hasPrefix("diff --git ") {
                flush()
                file = ""
            } else if gitLab && chunk.isEmpty && (line.hasPrefix("+++ ") || line.hasPrefix("--- ")) {
                let name = String(line.dropFirst(4))
                if name != "/dev/null" { file = String(name.dropFirst(name.hasPrefix("b/") || name.hasPrefix("a/") ? 2 : 0)) }
            } else if !gitLab && boundary && !line.isEmpty && !line.hasPrefix("@@ ") {
                flush()
                file = line
            } else if line.hasPrefix("@@ ") {
                flush()
                chunk.append(line)
            } else if !chunk.isEmpty && !line.isEmpty {
                chunk.append(line)
            }
            boundary = line.isEmpty
        }
        flush()
        return result.filter { hunk in
            let name = (hunk.path as NSString).lastPathComponent.lowercased()
            return !name.hasPrefix(".env") && ![".pem", ".key", ".p12", ".pfx"].contains(where: name.hasSuffix)
                && !["id_rsa", "id_ed25519", "id_ecdsa"].contains(name)
        }
    }

    public func example(instruction: String, editedPatch: String, answer: String) throws -> String {
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !editedPatch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AnswerDataset.Problem.invalid(1) }
        let prompt = instruction + "\n" + path + "\n" + editedPatch
        let row = ["messages": [["role": "user", "content": prompt], ["role": "assistant", "content": answer]]]
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
        let text = String(decoding: data, as: UTF8.self)
        try AnswerDataset.validate(text)
        return text
    }
}

extension ProjectDataset {
    public func addingTrainingExample(_ example: String) throws -> Self {
        guard example.split(separator: "\n").count == 1 else { throw AnswerDataset.Problem.invalid(1) }
        var copy = files
        copy[0] = copy[0].trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + example
        guard copy[0].utf8.count <= 32 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        try AnswerDataset.validate(copy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n"))
        return Self(files: copy)
    }
}
