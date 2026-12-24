import Foundation
import Testing
@testable import Environments

@Suite struct JobPreflightTests {
    @Test func connectionFailure() {
        for reply in [CommandOutput(status: 255, output: ""), CommandOutput(status: 0, output: "ready", timedOut: true)] {
            #expect(UnattendedJobs.report(reply, steps: [.connection, .folder]).failed == .connection)
        }
    }

    @Test func checksWithoutDeploying() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "probe-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var job = UnattendedJob(name: "Probe", folder: "~", runAt: Date.now.addingTimeInterval(600),
                                deploy: "touch 'ran'", check: "touch ran", rollback: "touch ran")
        func check(_ access: String = "", allowed: Set<JobScheduler> = [.background]) throws -> JobCheck? {
            let probe = UnattendedJobs.preflightScript(job, access: access, allowed: allowed)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", probe.script]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let reply = CommandOutput(status: process.terminationStatus, output: output)
            return UnattendedJobs.report(reply, steps: probe.steps).failed
        }
        #expect(try check() == nil)
        job.credentialFile = "../outside"
        #expect(try check() == .credential)
        job.credentialFile = "token"
        #expect(try check() == .credential)
        let secrets = home.appending(path: ".ai-studio/secrets")
        try FileManager.default.createDirectory(at: secrets, withIntermediateDirectories: true)
        let file = secrets.appending(path: "token")
        try Data("test-value".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(try check() == .credential)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: secrets.path)
        #expect(try check() == .credential)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: secrets.path)
        #expect(try check("test -r \"$AI_STUDIO_SECRET_FILE\"") == nil)
        try FileManager.default.createSymbolicLink(at: secrets.appending(path: "alias"), withDestinationURL: file)
        job.credentialFile = "alias"
        #expect(try check() == .credential)
        job.credentialFile = nil
        #expect(try check("exit 7") == .access)
        #expect(try check("exit 0") == nil)
        #expect(try check(allowed: []) == .scheduler)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "ran").path))
        job.folder = "~/doesn't exist"
        #expect(try check() == .folder)
        job.folder = "~"
        job.rollback = "if then"
        #expect(try check() == .rollback)
        job.rollback = ""
        job.runAt = .distantPast
        #expect(try check() == .time)
        job.timing = .immediate
        #expect(try check() == nil)
        job.timing = .weekly(days: [1], zone: "UTC")
        #expect(try check() == .scheduler)
        let jobs = home.appending(path: ".ai-studio/jobs")
        try FileManager.default.removeItem(at: jobs)
        try Data().write(to: jobs)
        #expect(try check() == .storage)
    }
}
