import Foundation
import Testing
@testable import BuiltinTools

struct NetTraceTests {
    private static let dotnet = "/opt/homebrew/bin/dotnet"

    private func inspect(_ url: URL) async throws -> ArtifactInspection {
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.format == report.format)
        #expect(remote.groups.map(\.rows) == report.groups.map(\.rows))
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    /// The runtime writes a real trace of the SDK host itself when EventPipe is enabled through the environment.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: dotnet)))
    func recordedRuntimeTrace() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let trace = folder.appending(path: "host.nettrace")
        var environment = ProcessInfo.processInfo.environment
        environment["DOTNET_EnableEventPipe"] = "1"
        environment["DOTNET_EventPipeOutputPath"] = trace.path
        environment["DOTNET_EventPipeConfig"] = "Microsoft-Windows-DotNETRuntime:0x1:4"
        environment["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1"
        let run = try await ProcessRunner.run(Self.dotnet, ["--version"], in: folder, environment: environment, timeout: .seconds(120))
        try #require(run.status == 0, "\(run.output)")

        let report = try await inspect(trace)
        #expect(report.format == "NetTrace")
        #expect(!report.incomplete)
        let header = rows(report, "header")
        #expect(header.contains("version = 4") || header.contains("version = 5"))
        #expect(header.contains("pointerSize = 8"))
        #expect(header.contains("lostEvents = 0"))
        #expect(header.contains("payloads = notDecoded"))
        #expect(!header.contains { $0.hasPrefix("eventsWithoutMetadata") })
        let events = Int(header.first { $0.hasPrefix("events = ") }?.dropFirst(9) ?? "") ?? 0
        #expect(events > 0)
        let providers = rows(report, "providers")
        #expect(providers.contains { $0.hasPrefix("\"Microsoft-Windows-DotNETRuntime\" events=") })
        let counted = providers.compactMap { Int($0.split(separator: "=").last ?? "") }.reduce(0, +)
        #expect(counted == events)
        #expect(rows(report, "eventTypes").contains { $0.hasPrefix("\"Microsoft-DotNETCore-EventPipe\" \"ProcessInfo\" id=1 ") })

        // A trace cut in half keeps its header and is marked partial.
        let data = try Data(contentsOf: trace)
        let cut = folder.appending(path: "cut.nettrace")
        try data.prefix(data.count / 2).write(to: cut)
        let partial = try await inspect(cut)
        #expect(partial.incomplete)
        #expect(rows(partial, "header").contains("pointerSize = 8"))
    }

    @Test func foreignFileIsRejected() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "x.nettrace")
        try Data("Nettrace\u{14}\0\0\0!NotSerialization.1".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(url) }
    }
}
