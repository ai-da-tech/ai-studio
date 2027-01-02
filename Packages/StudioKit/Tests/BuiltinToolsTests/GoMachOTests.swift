import Foundation
import Testing
@testable import BuiltinTools

struct GoMachOTests {
    /// Go function tables of darwin/arm64 and darwin/amd64 builds, thin and universal, match go tool nm.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go")))
    func machOFunctionTable() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "module example.com/mac\n\ngo 1.21\n".write(to: folder.appending(path: "go.mod"), atomically: true, encoding: .utf8)
        try "package main\n\nfunc main() { println(\"hi\") }\n".write(to: folder.appending(path: "main.go"), atomically: true, encoding: .utf8)
        for architecture in ["arm64", "amd64"] {
            var environment = ProcessInfo.processInfo.environment
            environment.merge(["GOOS": "darwin", "GOARCH": architecture, "CGO_ENABLED": "0", "GOFLAGS": "-buildvcs=false"]) { $1 }
            let build = try await ProcessRunner.run("/opt/homebrew/bin/go", ["build", "-o", architecture, "."], in: folder,
                                                    environment: environment, timeout: .seconds(300))
            try #require(build.status == 0, "\(build.output)")
        }
        let lipo = try await ProcessRunner.run("/usr/bin/lipo", ["-create", "amd64", "arm64", "-output", "universal"], in: folder, timeout: .seconds(30))
        try #require(lipo.status == 0, "\(lipo.output)")
        #if arch(arm64)
        let hostSlice = "arm64"
        #else
        let hostSlice = "amd64"
        #endif
        for (file, slice) in [("arm64", "arm64"), ("amd64", "amd64"), ("universal", hostSlice)] {
            let decoded = try #require(try GoFunctionTable.machORows(folder.appending(path: file)), "\(file)")
            #expect(!decoded.incomplete)
            #expect(decoded.rows.first == "format = 1.20+")
            #expect(decoded.rows.contains("package \"main\" functions=1"))
            let nm = try await ProcessRunner.run("/opt/homebrew/bin/go", ["tool", "nm", slice], in: folder, timeout: .seconds(120))
            try #require(nm.status == 0, "\(nm.output)")
            for symbol in ["main.main", "runtime.main"] {
                let address = try #require(nm.output.split(separator: "\n").first { $0.hasSuffix(" T \(symbol)") }?
                    .split(separator: " ").first)
                #expect(decoded.rows.contains("function \"\(symbol)\" entry=0x\(address)"), "\(file) \(symbol)")
            }
        }
        // app_macho reports the table of a bundle's Go executable.
        let macOS = folder.appending(path: "Go.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder.appending(path: "universal"), to: macOS.appending(path: "go-demo"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "go-demo"], format: .xml, options: 0)
            .write(to: folder.appending(path: "Go.app/Contents/Info.plist"))
        let report = try await AppMachO.inspect(folder.appending(path: "Go.app"))
        #expect(report.goFunctions?.contains("package \"main\" functions=1") == true)

        try Data("not a binary".utf8).write(to: folder.appending(path: "plain"))
        #expect(try GoFunctionTable.machORows(folder.appending(path: "plain")) == nil)
        #expect(try GoFunctionTable.machORows(URL(fileURLWithPath: "/bin/ls")) == nil)
    }
}
