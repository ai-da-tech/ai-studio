import Foundation
import Testing
@testable import Updates

@Suite struct DockerCredentialsTests {
    func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "docker-creds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "bin"), withIntermediateDirectories: true)
        return folder
    }

    func helper(_ name: String, in folder: URL) throws {
        let file = folder.appending(path: "bin/docker-credential-\(name)")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
    }

    @Test func dockerDesktopsLeftoverStoreGoesAndTheRestStays() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config.json")
        try Data(#"{"auths":{"harbor.example":{"auth":"eA=="}},"credsStore":"desktop","credHelpers":{"gcr.io":"gcloud","ghcr.io":"desktop"},"cliPluginsExtraDirs":["/x"]}"#.utf8).write(to: config)
        let bin = [root.appending(path: "bin").path(percentEncoded: false)]
        try helper("gcloud", in: root)
        #expect(DockerCredentials.missingHelpers(in: config, folders: bin) == ["desktop"])
        #expect(try DockerCredentials.repair(config, folders: bin) == "credsStore desktop removed, ghcr.io: desktop removed")
        let mended = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        #expect(mended["credsStore"] == nil && (mended["credHelpers"] as? [String: String]) == ["gcr.io": "gcloud"])
        #expect((mended["auths"] as? [String: Any])?["harbor.example"] != nil && mended["cliPluginsExtraDirs"] as? [String] == ["/x"])
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "config.json.before-ai-studio").path(percentEncoded: false)))
        #expect(try DockerCredentials.repair(config, folders: bin) == nil, "nothing more to mend")
    }

    @Test func theKeychainHelperTakesItsPlaceWhereItIsInstalled() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config.json")
        try Data(#"{"credsStore":"desktop"}"#.utf8).write(to: config)
        try helper("osxkeychain", in: root)
        let bin = [root.appending(path: "bin").path(percentEncoded: false)]
        #expect(try DockerCredentials.repair(config, folders: bin) == "credsStore desktop → osxkeychain")
        #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])?["credsStore"] as? String == "osxkeychain")
    }

    @Test func aHelperThatIsThereIsLeftAlone() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config.json")
        let text = #"{"credsStore":"desktop"}"#
        try Data(text.utf8).write(to: config)
        try helper("desktop", in: root)
        #expect(try DockerCredentials.repair(config, folders: [root.appending(path: "bin").path(percentEncoded: false)]) == nil)
        #expect(try String(contentsOf: config, encoding: .utf8) == text)
    }
}
