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

    private static func words(_ line: String) -> [String] {
        line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
    }

    private static func isBlockStart(_ line: String) -> Bool {
        guard let first = words(line).first?.lowercased() else { return false }
        return first == "host" || first == "match"
    }

    /// Names with a dedicated Host block. A shared block must never be edited as a single host.
    public static func singleHostNames(in config: String) -> Set<String> {
        Set(config.components(separatedBy: "\n").compactMap { line -> String? in
            let parts = words(line)
            guard parts.count == 2, parts[0].lowercased() == "host" else { return nil }
            return parts[1]
        })
    }

    /// Where `name`'s own block is: its `Host` line names it alone. Nil when there is none, or the line names others too.
    private static func block(of name: String, in lines: [String]) -> Range<Int>? {
        guard let start = lines.firstIndex(where: { let parts = words($0); return parts.first?.lowercased() == "host" && Array(parts.dropFirst()) == [name] })
        else { return nil }
        var end = start + 1
        while end < lines.count, !isBlockStart(lines[end]) { end += 1 }
        return start..<end
    }

    /// `name` as its own block has it, to be edited; nil when it has no block of its own.
    public static func host(named name: String, in config: String) -> Host? {
        let lines = config.components(separatedBy: "\n")
        guard let range = block(of: name, in: lines) else { return nil }
        var host = Host(name: name, address: "")
        var seen: Set<String> = []
        for line in lines[range].dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased(), value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\""))
            // As ssh reads them: the first value of a key counts.
            guard seen.insert(key).inserted else { continue }
            switch key {
            case "hostname": host.address = value
            case "user": host.user = value
            case "port": host.port = Int(value)
            case "identityfile": host.identityFile = value
            default: break
            }
        }
        return host
    }

    /// The config with `name` changed to `host`. In its own block only HostName, User, Port and IdentityFile change —
    /// the rest of what the user wrote there stays; a name that shares its `Host` line leaves it for a block of its own.
    public static func editing(_ name: String, to host: Host, in config: String) -> String {
        var lines = config.components(separatedBy: "\n")
        guard let range = block(of: name, in: lines) else { return adding(host, to: removing(name, from: config)) }
        let indent = lines[range].dropFirst().first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix { $0 == " " || $0 == "\t" }) }.flatMap { $0.isEmpty ? nil : $0 } ?? "  "
        let identity = host.identityFile.trimmingCharacters(in: .whitespaces)
        let wanted: [(key: String, word: String, value: String?)] = [
            ("hostname", "HostName", host.address.trimmingCharacters(in: .whitespaces).nilIfBlank),
            ("user", "User", host.user.trimmingCharacters(in: .whitespaces).nilIfBlank),
            ("port", "Port", host.port.map(String.init)),
            ("identityfile", "IdentityFile", identity.nilIfBlank.map { $0.contains(" ") ? "\"\($0)\"" : $0 }),
        ]
        var body = Array(lines[range].dropFirst())
        for item in wanted {
            let first = body.firstIndex { words($0).first?.lowercased() == item.key }
            if let value = item.value {
                if let first {
                    // An unchanged first value keeps its line as written, and any more of them (several keys).
                    if firstValue(of: item.key, in: body) != value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
                        body[first] = "\(indent)\(item.word) \(value)"
                    }
                } else {
                    // After the last option, before the blank lines and comments that belong to the next block.
                    var at = body.count
                    while at > 0, body[at - 1].trimmingCharacters(in: .whitespaces).isEmpty || body[at - 1].trimmingCharacters(in: .whitespaces).hasPrefix("#") { at -= 1 }
                    body.insert("\(indent)\(item.word) \(value)", at: at)
                }
            } else {
                body.removeAll { words($0).first?.lowercased() == item.key }
            }
        }
        lines.replaceSubrange(range, with: ["Host \(host.name.trimmingCharacters(in: .whitespaces))"] + body)
        return lines.joined(separator: "\n")
    }

    private static func firstValue(of key: String, in body: [String]) -> String? {
        for line in body {
            let parts = line.trimmingCharacters(in: .whitespaces).split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            if parts.count == 2, parts[0].lowercased() == key { return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\"")) }
        }
        return nil
    }

    /// Changes the file: kept readable by the user alone, as ssh wants it, and its last version beside it.
    public static func change(_ edit: (String) -> String, at url: URL = url) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let old: String
        do { old = try String(contentsOf: url, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { old = "" }
        func writePrivate(_ text: String, to destination: URL) throws {
            let temporary = destination.deletingLastPathComponent().appending(path: ".studio-ssh-\(UUID())")
            defer { try? fileManager.removeItem(at: temporary) }
            guard fileManager.createFile(atPath: temporary.path, contents: Data(text.utf8),
                                         attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            guard rename(temporary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if !old.isEmpty { try writePrivate(old, to: url.appendingPathExtension("ai-studio-backup")) }
        try writePrivate(edit(old), to: url)
    }
}

private extension String {
    var nilIfBlank: String? { isEmpty ? nil : self }
}
