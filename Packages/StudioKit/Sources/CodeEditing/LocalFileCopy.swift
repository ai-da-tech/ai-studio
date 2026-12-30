import Foundation

public enum LocalFileCopy {
    /// Keep both files when pasting into the original folder or over an existing name.
    public static func copy(_ source: URL, into folder: URL) throws -> URL {
        let manager = FileManager.default
        guard source.isFileURL, folder.isFileURL,
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let stem = source.deletingPathExtension().lastPathComponent
        let suffix = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
        var target = folder.appending(path: source.lastPathComponent)
        var number = 2
        while manager.fileExists(atPath: target.path) {
            target = folder.appending(path: "\(stem) \(number)\(suffix)")
            number += 1
        }
        try manager.copyItem(at: source, to: target)
        return target
    }
}
