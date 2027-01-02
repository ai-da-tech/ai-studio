import Foundation

/// Match the selected path and its descendants without following a symlink to its destination.
public struct LocalTrashTarget: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL

    public init(_ url: URL) { self.url = url }

    public func includes(_ candidate: URL) -> Bool {
        candidate.pathComponents.starts(with: url.pathComponents)
    }
}
