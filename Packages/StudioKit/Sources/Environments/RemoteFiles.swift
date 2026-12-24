import Foundation

/// An entry of a folder on a host, as the file manager lists it.
public struct RemoteEntry: Sendable, Hashable, Identifiable {
    public let name: String
    /// A folder, or a link to one: it opens.
    public let isFolder: Bool
    public let isLink: Bool
    public let size: Int64
    public let modified: Date?
    public let permissions: String
    public let owner: String
    public var id: String { name }
}

/// A process running on a host.
public struct RemoteProcess: Sendable, Hashable, Identifiable {
    public let pid: Int
    public let parent: Int
    public let user: String
    public let cpu: Double
    public let memory: Double
    /// Resident memory in kilobytes.
    public let resident: Int
    /// How long it has run, as ps writes it: `[[dd-]hh:]mm:ss`.
    public let elapsed: String
    public let command: String
    public var id: Int { pid }

    /// Compute one snapshot for both the table and its count, away from the UI thread.
    @concurrent public static func rows(_ processes: [RemoteProcess], search: String,
                                        order: [KeyPathComparator<RemoteProcess>]) async -> [RemoteProcess] {
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        var rows: [RemoteProcess] = []
        if words.isEmpty {
            rows = processes
        } else {
            for process in processes {
                guard !Task.isCancelled else { return [] }
                let text = "\(process.pid) \(process.user) \(process.command)".lowercased()
                if words.allSatisfy({ text.contains($0) }) { rows.append(process) }
            }
        }
        return Task.isCancelled ? [] : rows.sorted(using: order)
    }
}

/// What the file manager does on a host — any host, though it's meant for SSH ones: folders with sizes, dates
/// and owners, a file's bytes, new folders, renames and deletes, and the processes, which it can stop.
extension ProjectHost {
    /// A folder's listing or the process list arrives whole: thousands of lines, past the usual 100 KB.
    static var listingLimit: Int { 8_000_000 }

    /// The user's home folder on the host.
    public func home() async throws -> String {
        let result = try await run(#"printf '%s' "$HOME""#, in: "/", timeout: .seconds(30))
        guard result.status == 0, !result.output.isEmpty else { throw HostFailure(result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func entries(in folder: String) async throws -> [RemoteEntry] {
        // In sh whatever the user's shell: zsh stops on a pattern that matches nothing, fish reads it otherwise.
        let result = try await run("sh -c " + Shell.quote(RemoteListing.command(folder)), in: "/", timeout: .seconds(60), limit: Self.listingLimit)
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return RemoteListing.parse(result.output)
    }

    public func makeFolder(_ path: String) async throws {
        try await check("mkdir -- \(Shell.quote(path))")
    }

    public func move(_ path: String, to destination: String) async throws {
        try await check("mv -n -- \(Shell.quote(path)) \(Shell.quote(destination))")
    }

    /// Deletes a file or a folder with all it holds. The root, top-level folders and the home folder are refused.
    public func remove(_ path: String, home: String) async throws {
        guard RemoteListing.mayRemove(path, home: home) else { throw HostFailure("AI Studio doesn't delete \(path).") }
        try await check("rm -rf -- \(Shell.quote(path))")
    }

    public func processes() async throws -> [RemoteProcess] {
        let result = try await run("LC_ALL=C ps -eo pid=,ppid=,user=,pcpu=,pmem=,rss=,etime=,args=", in: "/", timeout: .seconds(30), limit: Self.listingLimit)
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return RemoteListing.parseProcesses(result.output)
    }

    /// Asks the process to stop (TERM), or stops it at once (KILL).
    public func signal(_ pid: Int, kill: Bool) async throws {
        try await check("kill -\(kill ? "KILL" : "TERM") \(pid)")
    }

    private func check(_ command: String) async throws {
        let result = try await run(command, in: "/", timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

public enum RemoteListing {
    /// GNU find where it has `-printf`, one `stat` an entry elsewhere (macOS, BusyBox); one line an entry:
    /// target type | own type | size | modified | permissions | owner | name.
    static func command(_ folder: String) -> String {
        """
        cd -- \(Shell.quote(folder)) || exit 1
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
          find . -mindepth 1 -maxdepth 1 -printf '%Y|%y|%s|%T@|%M|%u|%P\\n'
        else
          for f in .[!.]* ..?* *; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            if [ -d "$f" ]; then t=d; else t=f; fi
            if [ -L "$f" ]; then l=l; else l=$t; fi
            s=$(stat -c '%s|%Y|%A|%U' -- "$f" 2>/dev/null || stat -f '%z|%m|%Sp|%Su' -- "$f")
            printf '%s|%s|%s|%s\\n' "$t" "$l" "$s" "$f"
          done
        fi
        """
    }

    /// Folders first, then by name.
    public static func parse(_ output: String) -> [RemoteEntry] {
        output.split(separator: "\n").compactMap { line -> RemoteEntry? in
            let parts = line.split(separator: "|", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 7, !parts[6].isEmpty else { return nil }
            return RemoteEntry(name: parts[6], isFolder: parts[0] == "d", isLink: parts[1] == "l", size: Int64(parts[2]) ?? 0,
                               modified: Double(parts[3]).map { Date(timeIntervalSince1970: $0) }, permissions: parts[4], owner: parts[5])
        }
        .sorted { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
    }

    public static func parseProcesses(_ output: String) -> [RemoteProcess] {
        output.split(separator: "\n").compactMap { line -> RemoteProcess? in
            let parts = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 7, let pid = Int(parts[0]) else { return nil }
            return RemoteProcess(pid: pid, parent: Int(parts[1]) ?? 0, user: parts[2], cpu: Double(parts[3]) ?? 0, memory: Double(parts[4]) ?? 0,
                                 resident: Int(parts[5]) ?? 0, elapsed: parts[6], command: parts.count > 7 ? parts[7] : "")
        }
    }

    /// Not `/`, not a folder right under it, not the home folder or one above it.
    public static func mayRemove(_ path: String, home: String) -> Bool {
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard parts.count >= 2, !parts.contains("..") else { return false }
        let normalized = "/" + parts.joined(separator: "/")
        let homeNormalized = "/" + home.split(separator: "/").joined(separator: "/")
        return normalized != homeNormalized && !homeNormalized.hasPrefix(normalized + "/")
    }

    /// `folder` and `name` joined.
    public static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }
}
