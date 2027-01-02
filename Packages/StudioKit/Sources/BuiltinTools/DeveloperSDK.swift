import CryptoKit
import Foundation

/// Local, on-demand development tools. Discovery never runs downloaded code.
public enum DeveloperSDK: String, CaseIterable, Sendable {
    case dotnet = ".NET SDK 10"
    case jdk = "Microsoft OpenJDK 21"
    case go = "Go"
    case android = "Android SDK Command-line Tools"

    public var installed: Bool {
        let files = FileManager.default
        switch self {
        case .jdk: return AndroidBuildTool.javaHome().map { files.isExecutableFile(atPath: $0 + "/bin/javac") } ?? false
        case .android: return InspectionSDK().manager != nil
        case .go: return ProcessRunner.toolPath.split(separator: ":").contains { files.isExecutableFile(atPath: $0 + "/go") }
        case .dotnet:
            return ["/usr/local/share/dotnet", NSHomeDirectory() + "/.dotnet", "/opt/homebrew/opt/dotnet/libexec",
                    "/usr/local/opt/dotnet/libexec"].contains { root in
                guard files.isExecutableFile(atPath: root + "/dotnet") else { return false }
                let versions = (try? files.contentsOfDirectory(atPath: root + "/sdk")) ?? []
                return versions.contains { $0.hasPrefix("10.") && files.fileExists(atPath: root + "/sdk/" + $0 + "/dotnet.dll") }
            }
        }
    }

    public struct Package: Sendable {
        public let url: URL
        public let checksum: String
        public let version: String

        init(_ url: URL, _ checksum: String, _ version: String, length: Int = 64) throws {
            guard url.scheme == "https", checksum.utf8.count == length, checksum.allSatisfy(\.isHexDigit),
                  !version.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            self.url = url
            self.checksum = checksum.lowercased()
            self.version = version
        }

        func verify(_ file: URL) throws {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash256 = SHA256(), hash512 = SHA512()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                if checksum.count == 128 { hash512.update(data: chunk) } else { hash256.update(data: chunk) }
            }
            let bytes = checksum.count == 128 ? Array(hash512.finalize()) : Array(hash256.finalize())
            guard bytes.map({ String(format: "%02x", $0) }).joined() == checksum else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    static func dotnetPackage(_ data: Data, arch: String) throws -> Package {
        struct Feed: Decodable {
            struct Release: Decodable {
                struct SDK: Decodable {
                    struct File: Decodable { let rid: String; let url: URL; let hash: String }
                    let version: String
                    let files: [File]
                }
                let sdk: SDK?
            }
            let releases: [Release]
        }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        for sdk in feed.releases.compactMap(\.sdk) where sdk.version.hasPrefix("10.") && !sdk.version.contains("-") {
            let name = "dotnet-sdk-\(sdk.version)-osx-\(arch).pkg"
            if let file = sdk.files.first(where: { $0.rid == "osx-" + arch &&
                $0.url.absoluteString == "https://builds.dotnet.microsoft.com/dotnet/Sdk/\(sdk.version)/" + name }) {
                return try Package(file.url, file.hash, sdk.version, length: 128)
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    static func goPackage(_ data: Data, arch: String) throws -> Package {
        struct Release: Decodable {
            struct File: Decodable { let filename: String; let sha256: String }
            let files: [File]
            let version: String
            let stable: Bool
        }
        for release in try JSONDecoder().decode([Release].self, from: data) where release.stable {
            let name = release.version + ".darwin-" + arch + ".pkg"
            if let file = release.files.first(where: { $0.filename == name }),
               !name.contains("/"), let url = URL(string: "https://go.dev/dl/" + name) {
                return try Package(url, file.sha256, release.version)
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    public func resolve() async throws -> Package {
        func metadata(_ path: String) async throws -> Data {
            guard let url = URL(string: path) else { throw URLError(.badURL) }
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
                  data.count <= 16_777_216 else { throw URLError(.badServerResponse) }
            return data
        }
        #if arch(arm64)
        let arch = (dotnet: "arm64", go: "arm64", jdk: "aarch64")
        #else
        let arch = (dotnet: "x64", go: "amd64", jdk: "x64")
        #endif
        switch self {
        case .dotnet:
            let feed = try await metadata("https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json")
            return try Self.dotnetPackage(feed, arch: arch.dotnet)
        case .go:
            return try Self.goPackage(await metadata("https://go.dev/dl/?mode=json"), arch: arch.go)
        case .jdk:
            let version = "21.0.13.1-1"
            let path = "https://aka.ms/download-jdk/microsoft-jdk-\(version)-macos-\(arch.jdk).pkg"
            let data = try await metadata(path + ".sha256sum.txt")
            guard let hash = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).first,
                  let url = URL(string: path) else { throw URLError(.badServerResponse) }
            return try Package(url, String(hash), version)
        case .android:
            return try Package(URL(string: "https://dl.google.com/android/repository/commandlinetools-mac-13114758_latest.zip")!,
                               "5673201e6f3869f418eeed3b5cb6c4be7401502b0daae1b12a29d164d647a54e", "13114758")
        }
    }

    /// A nil result means sdkmanager is installed. Other packages still require macOS Installer approval.
    public func prepare() async throws -> URL? {
        let package = try await resolve()
        let (file, response) = try await URLSession.shared.download(from: package.url)
        let files = FileManager.default
        defer { try? files.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
            throw URLError(.badServerResponse)
        }
        try package.verify(file)
        try Task.checkCancellation()
        if self == .android {
            guard let root = InspectionSDK().roots.first else { throw CocoaError(.fileNoSuchFile) }
            try await Self.installManager(file, root: root)
            return nil
        }
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let target = folder.appending(path: package.url.lastPathComponent)
        do {
            try files.moveItem(at: file, to: target)
            let check = try await ProcessRunner.run("/usr/sbin/spctl", ["--assess", "--type", "install", target.path], timeout: .seconds(60))
            guard check.status == 0, !check.timedOut else { throw CocoaError(.fileReadNoPermission) }
            return target
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    static func installManager(_ file: URL, root: String) async throws {
        let files = FileManager.default
        let folder = URL(filePath: root).appending(path: "cmdline-tools")
        let staging = folder.appending(path: UUID().uuidString)
        let destination = folder.appending(path: "latest")
        guard !files.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        let result = try await ProcessRunner.run("/usr/bin/ditto", ["-x", "-k", file.path, staging.path])
        let tools = staging.appending(path: "cmdline-tools")
        guard !result.timedOut, result.status == 0, files.isExecutableFile(atPath: tools.appending(path: "bin/sdkmanager").path)
        else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try files.moveItem(at: tools, to: destination)
    }
}
