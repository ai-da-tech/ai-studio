import Environments
import Foundation

/// Resolve each server independently. A nested tsconfig can live below angular.json.
public enum WebProjectRoots {
    public static func needsLookup(_ path: String) -> Bool {
        guard let spec = LanguageServerSpec.forFile((path as NSString).lastPathComponent)?.spec else { return false }
        return ["typescript", "vue", "angular"].contains(spec.id)
    }

    /// Probe only known marker names in one remote round trip. Return numeric indices so
    /// spaces, quotes and line breaks in directory names never affect result parsing.
    public static func find(path: String, repository: String, host: any ProjectHost) async throws -> [String: String] {
        let name = (path as NSString).lastPathComponent
        guard needsLookup(path), let main = LanguageServerSpec.forFile(name)?.spec else { return [:] }
        let specs = [main] + LanguageServerSpec.companions(for: name) + LanguageServerSpec.linters(for: name)
        // Never resolve a remote path through the Mac's filesystem or symlinks.
        guard repository.hasPrefix("/"), path.hasPrefix("/"),
              !path.split(separator: "/").contains(".."), !repository.split(separator: "/").contains("..") else { return [:] }
        var root = repository
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        var folder = (path as NSString).deletingLastPathComponent
        var folders: [String] = []
        while folder == root || folder.hasPrefix(root == "/" ? "/" : root + "/") {
            folders.append(folder)
            if folder == root || folder == "/" { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        guard !folders.isEmpty else { return [:] }
        let checks = specs.enumerated().map { index, spec in
            let tests = spec.rootMarkers(for: path).map { "[ -f \"$dir\"/" + LanguageServer.quote($0) + " ]" }.joined(separator: " || ")
            return "if " + tests + "; then echo " + String(index) + " \"$i\"; fi"
        }
        let script = """
        i=0
        for dir in \(folders.map(LanguageServer.quote).joined(separator: " ")); do
        \(checks.joined(separator: "\n"))
        i=$((i+1))
        done
        """
        let output = try await host.run(script, in: root, timeout: .seconds(5))
        guard output.status == 0, !output.timedOut else { return [:] }
        var result: [String: String] = [:]
        for line in output.output.split(separator: "\n") {
            let pair = line.split(separator: " ")
            guard pair.count == 2, let spec = Int(pair[0]), let directory = Int(pair[1]),
                  specs.indices.contains(spec), folders.indices.contains(directory),
                  result[specs[spec].id] == nil else { continue }
            result[specs[spec].id] = folders[directory]
        }
        return result
    }
}
