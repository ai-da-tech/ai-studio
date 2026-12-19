import CodeEditing
import Environments
import Foundation

/// Only names cross the host boundary. Never open an environment file in the editor to make suggestions.
actor ProjectCompletionIndex {
    private struct Key: Hashable {
        let host: String
        let root: String
        let source: ProjectCompletion
    }
    private var cache: [Key: (Date, [String])] = [:]

    func names(_ source: ProjectCompletion, file: String, root: String, host: any ProjectHost) async -> [String] {
        let folder: String
        if case .directory(let relative) = source {
            let base = (file as NSString).deletingLastPathComponent
            folder = ((base as NSString).appendingPathComponent(relative) as NSString).standardizingPath
            guard folder == root || folder.hasPrefix(root + "/") else { return [] }
        } else { folder = root }
        let key = Key(host: host.identity, root: folder, source: source)
        if let (date, names) = cache[key], date.timeIntervalSinceNow > -15 { return names }
        let names: [String]
        switch source {
        case .directory:
            names = ((try? await host.list(folder)) ?? []).filter { $0 != ".git/" }.sorted()
        case .environment, .classes:
            let script = source == .environment ? #"""
            for file in .env .env.*; do
                [ -f "$file" ] && [ ! -L "$file" ] || continue
                sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' "$file"
            done | sort -u
            """# : #"""
            find . -type d \( -name .git -o -name node_modules -o -name build -o -name dist -o -name .build \) -prune -o \
              -type f \( -name '*.css' -o -name '*.scss' -o -name '*.less' \) -size -1024k \
              -exec grep -hoE '\.[A-Za-z_][A-Za-z0-9_-]*' {} + | cut -c2- | head -n 10000 | sort -u
            """#
            let result = try? await host.run(script, in: root, timeout: .seconds(4), limit: 150_000)
            names = (result?.output ?? "").split(separator: "\n").map(String.init).filter {
                !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            }
        }
        if cache.count >= 64 { cache.removeAll() }
        cache[key] = (Date(), names)
        return names
    }
}
