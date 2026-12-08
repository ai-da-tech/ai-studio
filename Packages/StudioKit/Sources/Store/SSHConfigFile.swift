import Foundation

/// Hosts added to and removed from `~/.ssh/config` by the Servers page, the rest of the file kept as the user wrote it.
public enum SSHConfigFile {
    public static var url: URL { URL.homeDirectory.appending(path: ".ssh/config") }

    /// What a new Host block holds.
    public struct Host: Equatable, Sendable {
        public var name: String
        public var address: String
        public var user: String
        public var port: Int?
        public var identityFile: String

        public init(name: String, address: String, user: String = "", port: Int? = nil, identityFile: String = "") {
            self.name = name
            self.address = address
            self.user = user
            self.port = port
            self.identityFile = identityFile
        }

        /// Why it can't be saved, or nil: a name of one word without wildcards, and somewhere to go.
        public var problem: String? {
            let name = name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { return String(localized: "Name the server.") }
            if name.contains(where: { $0.isWhitespace || "*?!#".contains($0) }) { return String(localized: "The name is one word, without * ? ! or #.") }
            if address.trimmingCharacters(in: .whitespaces).contains(where: \.isWhitespace) { return String(localized: "The address is one word.") }
            if let port, !(1...65535).contains(port) { return String(localized: "The port is from 1 to 65535.") }
            return nil
        }
    }

    /// The config with a block for `host` at its end.
    public static func adding(_ host: Host, to config: String) -> String {
        var lines = ["Host \(host.name.trimmingCharacters(in: .whitespaces))"]
        let address = host.address.trimmingCharacters(in: .whitespaces)
        if !address.isEmpty { lines.append("  HostName \(address)") }
        let user = host.user.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty { lines.append("  User \(user)") }
        if let port = host.port { lines.append("  Port \(port)") }
        let identity = host.identityFile.trimmingCharacters(in: .whitespaces)
        if !identity.isEmpty { lines.append("  IdentityFile \(identity.contains(" ") ? "\"\(identity)\"" : identity)") }
        var text = config
        while text.hasSuffix("\n\n") { text.removeLast() }
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        return text + lines.joined(separator: "\n") + "\n"
    }

    /// The config without `name`: its block goes when the block is for it alone, or the name leaves a `Host` line
    /// that names others too. Comments right above a removed block go with it.
    public static func removing(_ name: String, from config: String) -> String {
        var lines = config.components(separatedBy: "\n")
        func words(_ line: String) -> [String] {
            line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
        }
        func isBlockStart(_ line: String) -> Bool {
            guard let first = words(line).first?.lowercased() else { return false }
            return first == "host" || first == "match"
        }
        var index = 0
        while index < lines.count {
            let parts = words(lines[index])
            guard parts.first?.lowercased() == "host", parts.dropFirst().contains(name) else { index += 1; continue }
            let names = parts.dropFirst().filter { $0 != name }
            if !names.isEmpty {
                lines[index] = "Host " + names.joined(separator: " ")
                index += 1
                continue
            }
            var end = index + 1
            while end < lines.count, !isBlockStart(lines[end]) { end += 1 }
            // The next block's own comments stay with it.
            while end > index + 1, lines[end - 1].trimmingCharacters(in: .whitespaces).hasPrefix("#") || lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                end -= 1
            }
            var start = index
            while start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).hasPrefix("#") { start -= 1 }
            lines.removeSubrange(start..<end)
            // No two blank lines where the block was.
            while start < lines.count, start > 0, lines[start].trimmingCharacters(in: .whitespaces).isEmpty,
                  lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                lines.remove(at: start)
            }
            index = start
        }
        return lines.joined(separator: "\n")
    }

    /// Changes the file: kept readable by the user alone, as ssh wants it, and its last version beside it.
    public static func change(_ edit: (String) -> String, at url: URL = url) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !old.isEmpty {
            try Data(old.utf8).write(to: url.appendingPathExtension("ai-studio-backup"), options: .atomic)
        }
        try Data(edit(old).utf8).write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
    }
}
