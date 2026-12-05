import Foundation

/// VS Code's run and debug settings for a repository's clone in a sandbox or container. Many repositories ignore
/// `.vscode/`, so a clone has no `launch.json` or `tasks.json` and the Debug menu there would be empty; the
/// Mac's copies are brought in. A file the clone already has — tracked, or changed inside — is left as it is.
public enum WorkspaceSettings {
    public static let files = ["launch.json", "tasks.json", "settings.json", "extensions.json"]

    /// Copies each folder's `.vscode` files from this Mac to the same path on `host` where the host has none;
    /// returns the paths copied.
    @discardableResult
    public static func bring(_ folders: [String], to host: any ProjectHost) async -> [String] {
        var copied: [String] = []
        for folder in folders {
            for file in files {
                let path = (folder as NSString).appendingPathComponent(".vscode/\(file)")
                guard let data = FileManager.default.contents(atPath: path) else { continue }
                if (try? await host.read(path)) != nil { continue }
                do {
                    try await host.write(data, to: path)
                    copied.append(path)
                } catch {
                    continue
                }
            }
        }
        return copied
    }
}
