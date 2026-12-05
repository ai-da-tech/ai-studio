import Foundation
import Updates

public typealias EngineTransport = UpdateTransport
public typealias EngineRelease = ReleaseTool.Release

public struct EngineError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The engine AI Studio runs models on this Mac with: mistral.rs, a Rust inference engine with Metal kernels for
/// Apple silicon, as the single binary its GitHub releases publish (it links only macOS's own frameworks). Nothing
/// is built in: it comes from the release, checked against GitHub's SHA-256, kept in AI Studio's folder, and a newer
/// release is offered when there is one.
public enum EngineInstaller {
    public static let repository = "EricLBuehler/mistral.rs"
    public static let command = "mistralrs"

    public typealias Installed = ReleaseTool.Installed

    /// `~/Library/Application Support/AI Studio/engines/mistralrs`.
    public static var folder: URL { tool().folder }

    public static func tool(in folder: URL? = nil) -> ReleaseTool {
        // The Metal build, the only one for macOS.
        let name: @Sendable (String) -> String = { _ in "mistralrs-metal-aarch64-apple-darwin.tar.gz" }
        if let folder { return ReleaseTool(repository: repository, command: command, folder: folder, assetName: name) }
        return ReleaseTool(repository: repository, command: command, folder: "engines/mistralrs", assetName: name)
    }

    public static func installed(in folder: URL? = nil) -> Installed? {
        tool(in: folder).installed()
    }

    public static func latest(transport: @escaping EngineTransport = urlSessionUpdateTransport) async throws -> EngineRelease {
        try await tool().latest(transport: transport)
    }

    static func release(in json: Any) -> EngineRelease? {
        tool().release(in: json)
    }

    public static func isNewer(_ release: EngineRelease, than installed: Installed?) -> Bool {
        tool().isNewer(release, than: installed)
    }

    @discardableResult
    public static func install(_ release: EngineRelease, in folder: URL? = nil,
                               transport: @escaping EngineTransport = urlSessionUpdateTransport) async throws -> Installed {
        try await tool(in: folder).install(release, transport: transport)
    }

    /// Removes the engine; the models it downloaded stay.
    public static func uninstall() throws {
        try tool().uninstall()
    }
}
