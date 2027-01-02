import Foundation

public enum FileSynchronization: Equatable, Sendable {
    case unchanged, reload, synchronized, conflict, unsupported

    /// Swift string equality considers canonically equivalent spellings equal. Saving must preserve the exact bytes.
    public static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        var left = lhs
        var right = rhs
        return left.withUTF8 { a in
            right.withUTF8 { b in
                guard a.count == b.count else { return false }
                guard let start = a.baseAddress, let other = b.baseAddress else { return a.isEmpty }
                return start == other || memcmp(start, other, a.count) == 0
            }
        }
    }

    public static func compare(saved: String, edited: String, disk: Data, limit: Int = 8_000_000) -> Self {
        guard disk.count <= limit, !disk.prefix(8000).contains(0),
              String(data: disk, encoding: .utf8) != nil else { return .unsupported }
        if disk.elementsEqual(saved.utf8) { return .unchanged }
        if disk.elementsEqual(edited.utf8) { return .synchronized }
        return sameBytes(edited, saved) ? .reload : .conflict
    }

    /// Also detects atomic replacement and recreation with the same size and modification date.
    public struct Stamp: Equatable, Sendable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        public static func read(_ url: URL) async -> Self? {
            await Task.detached(priority: .utility) { stamp(url) }.value
        }

        /// One background pass over cached folders, without enumerating their contents.
        public static func folders(_ urls: [URL]) async -> [URL: Self] {
            await Task.detached(priority: .utility) {
                var result = [URL: Self]()
                for url in urls { result[url] = stamp(url) }
                return result
            }.value
        }

        private static func stamp(_ url: URL) -> Self? {
            var info = stat()
            guard stat(url.path(percentEncoded: false), &info) == 0 else { return nil }
            return Self(inode: info.st_ino, size: info.st_size,
                        seconds: info.st_ctimespec.tv_sec, nanos: info.st_ctimespec.tv_nsec)
        }
    }
}
