import Foundation
import Updates

/// llama.cpp, the local engine for models on this Mac: GGUF models — quantized ahead, as most mixture-of-experts
/// models that fit a laptop are published — served by `llama-server` with Metal. Its project marks a stable release
/// (`v1.1.1`) whose only file, `nightly-tag.txt`, names the build it stands for (`b12977`); the build's archive for
/// Apple silicon comes from that build's release, checked against GitHub's SHA-256, and is kept whole — the server
/// with the libraries beside it.
public enum LlamaInstaller {
    public static let repository = "ggml-org/llama.cpp"
    public static let command = "llama-server"

    public static func tool(in folder: URL? = nil) -> ReleaseTool {
        let name: @Sendable (String) -> String = { tag in "llama-\(tag)-bin-macos-arm64.tar.gz" }
        let feed: @Sendable (@escaping UpdateTransport) async throws -> ReleaseTool.Release = { transport in
            try await latest(transport: transport)
        }
        if let folder {
            return ReleaseTool(repository: repository, command: command, folder: folder, treeExecutable: command, feed: feed, assetName: name)
        }
        return ReleaseTool(repository: repository, command: command, folder: "engines/llama.cpp", treeExecutable: command, feed: feed, assetName: name)
    }

    public static func installed(in folder: URL? = nil) -> ReleaseTool.Installed? {
        tool(in: folder).installed()
    }

    /// The build the latest stable release names.
    static func latest(transport: @escaping UpdateTransport) async throws -> ReleaseTool.Release {
        let stable = try await json(URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!, transport: transport)
        guard let tag = try await buildTag(of: stable, transport: transport) else {
            throw UpdateError("llama.cpp’s latest release doesn’t say which build it is.")
        }
        return try await release(tag: tag, transport: transport)
    }

    static func release(tag: String, transport: @escaping UpdateTransport) async throws -> ReleaseTool.Release {
        guard isBuildTag(tag) else { throw CocoaError(.fileReadCorruptFile) }
        let build = try await json(URL(string: "https://api.github.com/repos/\(repository)/releases/tags/\(tag)")!, transport: transport)
        guard let release = release(in: build, tag: tag) else {
            throw UpdateError("llama.cpp \(tag) has no build for Apple silicon with its SHA-256.")
        }
        return release
    }

    /// The build a stable release stands for: the text of its `nightly-tag.txt`, or its own tag when it is a build.
    static func buildTag(of release: Any, transport: @escaping UpdateTransport) async throws -> String? {
        guard let release = release as? [String: Any], let tag = release["tag_name"] as? String else { return nil }
        if isBuildTag(tag) { return tag }
        let assets = release["assets"] as? [[String: Any]] ?? []
        guard let url = assets.first(where: { $0["name"] as? String == "nightly-tag.txt" })?["browser_download_url"] as? String,
              let address = URL(string: url) else { return nil }
        let (data, response) = try await transport(URLRequest(url: address))
        guard response.statusCode == 200 else { return nil }
        let named = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return isBuildTag(named) ? named : nil
    }

    public static func isBuildTag(_ tag: String) -> Bool { tag.wholeMatch(of: /b\d+/) != nil }

    /// The build's archive for Apple silicon, as GitHub's API describes the build's release (a pre-release).
    static func release(in json: Any, tag: String) -> ReleaseTool.Release? {
        guard let release = json as? [String: Any] else { return nil }
        let name = "llama-\(tag)-bin-macos-arm64.tar.gz"
        let assets = release["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == name }),
              let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
              let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else { return nil }
        let sha = String(digest.dropFirst("sha256:".count)).lowercased()
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return nil }
        return ReleaseTool.Release(tag: tag, archive: url, sha256: sha, size: asset["size"] as? Int ?? 0,
                                   page: (release["html_url"] as? String).flatMap(URL.init(string:)))
    }

    private static func json(_ url: URL, transport: @escaping UpdateTransport) async throws -> Any {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard response.statusCode == 200 else { throw UpdateError("GitHub answered \(response.statusCode) for llama.cpp’s releases.") }
        return try JSONSerialization.jsonObject(with: data)
    }
}
