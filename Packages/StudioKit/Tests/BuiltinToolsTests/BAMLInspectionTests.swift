import Foundation
import Testing
@testable import BuiltinTools

struct BAMLInspectionTests {
    private static let dotnet = "/opt/homebrew/bin/dotnet"

    private func inspect(_ name: String, _ data: Data) async throws -> ArtifactInspection {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name)
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.groups.map(\.rows) == report.groups.map(\.rows))
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    /// Compiles a small WPF control library; the markup compiler runs on macOS with Windows targeting enabled.
    private func wpfBuild() async throws -> (baml: Data, resources: Data, library: Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try """
        <Project Sdk="Microsoft.NET.Sdk">
          <PropertyGroup><OutputType>Library</OutputType><TargetFramework>net8.0-windows</TargetFramework><UseWPF>true</UseWPF>\
        <EnableWindowsTargeting>true</EnableWindowsTargeting><AssemblyName>W</AssemblyName></PropertyGroup>
        </Project>
        """.write(to: folder.appending(path: "W.csproj"), atomically: true, encoding: .utf8)
        try """
        <UserControl x:Class="W.Main" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" \
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" xmlns:local="clr-namespace:W">
          <UserControl.Resources>
            <SolidColorBrush x:Key="Accent" Color="Red"/>
            <Style TargetType="Button"><Setter Property="Margin" Value="4"/></Style>
          </UserControl.Resources>
          <StackPanel><TextBlock x:Name="Title" Text="HelloSecretText" Foreground="{StaticResource Accent}"/>\
        <Button Content="Go" Click="OnGo" Width="80"/></StackPanel>
        </UserControl>
        """.write(to: folder.appending(path: "Main.xaml"), atomically: true, encoding: .utf8)
        try """
        namespace W { public partial class Main { public Main() { InitializeComponent(); } void OnGo(object s, System.Windows.RoutedEventArgs e) {} } }
        """.write(to: folder.appending(path: "Main.xaml.cs"), atomically: true, encoding: .utf8)
        let build = try await ProcessRunner.run(Self.dotnet, ["build", "-c", "Release", "-o", "out", "--nologo"], in: folder, timeout: .seconds(300))
        try #require(build.status == 0, "\(build.output)")
        let obj = folder.appending(path: "obj/Release/net8.0-windows")
        return (try Data(contentsOf: obj.appending(path: "Main.baml")), try Data(contentsOf: obj.appending(path: "W.g.resources")),
                try Data(contentsOf: folder.appending(path: "out/W.dll")))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: dotnet)))
    func compiledMarkup() async throws {
        let built = try await wpfBuild()
        let report = try await inspect("Main.baml", built.baml)
        #expect(report.format == "WPF BAML")
        #expect(!report.incomplete)
        let header = rows(report, "header")
        #expect(header.contains("versions = reader=0.96 updater=0.96 writer=0.96"))
        #expect(header.contains("root = W.Main") && header.contains("documentEnd = yes") && header.contains("elements = 8 maximumDepth=4"))
        #expect(header.contains("connectionIds = 2") && header.contains("keys = 2") && header.contains("properties = 9"))
        #expect(rows(report, "assemblies").contains { $0.hasPrefix("id=0 \"W, Version=1.0.0.0") })
        #expect(rows(report, "types").contains("id=0 \"W.Main\" assembly=0"))
        #expect(rows(report, "attributes").contains { $0.contains("\"Resources\"") })
        #expect(rows(report, "strings").contains("id=0 \"Accent\""))
        #expect(rows(report, "namespaces").contains { $0.hasPrefix("xmlns:local = \"clr-namespace:W\"") })
        // Property values and text stay out of the report.
        let everything = report.groups.flatMap(\.rows).joined(separator: "\n")
        #expect(!everything.contains("HelloSecretText") && !everything.contains("\"Red\""))

        let set = try await inspect("W.g.resources", built.resources)
        #expect(!set.incomplete)
        #expect(rows(set, "baml") == ["\"main.baml\" root=W.Main records=\(header.first { $0.hasPrefix("records = ") }!.dropFirst(10)) elements=8 types=1"])

        let library = try await inspect("W.dll", built.library)
        #expect(!library.incomplete)
        #expect(rows(library, "baml").first?.hasPrefix("\"W.g.resources\" \"main.baml\" root=W.Main ") == true)

        // Cutting the stream short is reported, not hidden.
        let cut = try await inspect("Main.baml", built.baml.prefix(built.baml.count / 2))
        #expect(cut.incomplete)
        #expect(rows(cut, "header").contains("documentEnd = no"))
    }

    @Test func rejectsOtherFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "fake.baml")
        try Data("not baml at all, not baml".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(url) }
        // An unknown record type stops the walk and marks the report incomplete.
        var bytes = Data([12, 0, 0, 0]) + Data("MSBAML".utf16.flatMap { [UInt8($0), 0] })
        bytes += Data([0, 0, 0x60, 0, 0, 0, 0x60, 0, 0, 0, 0x60, 0, 1, 0, 0xff, 0xff, 0xff, 0xff, 0, 0xee])
        let document = BAMLInspection.read(bytes)
        #expect(document.incomplete && document.stop == "unsupported(238) at 35" && document.records == 1)
    }
}
