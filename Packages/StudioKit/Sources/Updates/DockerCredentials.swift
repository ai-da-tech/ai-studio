import Foundation

/// Docker's credential helpers as `~/.docker/config.json` names them. Docker Desktop, removed, leaves
/// `"credsStore": "desktop"` behind, and with its helper gone every pull fails — "error getting credentials" — even
/// of public images, in Terminal too. A helper named and nowhere to be found is replaced by macOS's keychain one
/// where it is installed, else taken out, so docker keeps its logins in the file as it does without a helper; the
/// file as it was is kept beside it. A helper that is there is never touched.
public enum DockerCredentials {
    /// docker's config: `$DOCKER_CONFIG/config.json`, else `~/.docker/config.json`.
    public static var configFile: URL {
        let folder = ProcessInfo.processInfo.environment["DOCKER_CONFIG"].map { URL(filePath: $0) }
            ?? URL.homeDirectory.appending(path: ".docker")
        return folder.appending(path: "config.json")
    }

    /// Where docker may find a helper: its PATH, and Homebrew's and Docker Desktop's folders, which an app started
    /// from the Dock lacks on its PATH.
    public static var helperFolders: [String] {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return path + ["/opt/homebrew/bin", "/usr/local/bin", "/Applications/Docker.app/Contents/Resources/bin"]
    }

    static func helperExists(_ name: String, in folders: [String]) -> Bool {
        folders.contains { FileManager.default.isExecutableFile(atPath: ($0 as NSString).appendingPathComponent("docker-credential-\(name)")) }
    }

    /// The helpers the config names that can't be found: `credsStore`'s and those of `credHelpers`.
    public static func missingHelpers(in config: URL = configFile, folders: [String] = helperFolders) -> [String] {
        guard let data = try? Data(contentsOf: config), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var names: [String] = []
        if let store = root["credsStore"] as? String, !store.isEmpty { names.append(store) }
        names += (root["credHelpers"] as? [String: String] ?? [:]).values
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted && !helperExists($0, in: folders) }
    }

    /// Mends the config if it names a helper that isn't there; says what it did, or nil when nothing needed it.
    @discardableResult
    public static func repair(_ config: URL = configFile, folders: [String] = helperFolders) throws -> String? {
        let missing = missingHelpers(in: config, folders: folders)
        guard !missing.isEmpty else { return nil }
        let data = try Data(contentsOf: config)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let keychain = helperExists("osxkeychain", in: folders)
        var done: [String] = []
        if let store = root["credsStore"] as? String, missing.contains(store) {
            if keychain {
                root["credsStore"] = "osxkeychain"
                done.append("credsStore \(store) → osxkeychain")
            } else {
                root["credsStore"] = nil
                done.append("credsStore \(store) removed")
            }
        }
        if var helpers = root["credHelpers"] as? [String: String] {
            for (registry, helper) in helpers where missing.contains(helper) {
                helpers[registry] = nil
                done.append("\(registry): \(helper) removed")
            }
            root["credHelpers"] = helpers.isEmpty ? nil : helpers
        }
        let backup = config.deletingLastPathComponent().appending(path: "config.json.before-ai-studio")
        if !FileManager.default.fileExists(atPath: backup.path(percentEncoded: false)) {
            try data.write(to: backup)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path(percentEncoded: false))
        }
        let written = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        // Its permissions as they were: the file may hold logins.
        let permissions = (try? FileManager.default.attributesOfItem(atPath: config.path(percentEncoded: false)))?[.posixPermissions] as? Int ?? 0o600
        try written.write(to: config, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: config.path(percentEncoded: false))
        return done.joined(separator: ", ")
    }
}
