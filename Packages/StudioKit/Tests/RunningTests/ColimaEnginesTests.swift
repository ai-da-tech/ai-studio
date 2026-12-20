import Darwin
import Foundation
@testable import Running
import Testing

/// A docker engine's socket that answers `/_ping` as long as it is open.
final class FakeDockerSocket: @unchecked Sendable {
    private var descriptor: Int32 = -1
    let path: String
    private let response: String

    init(path: String, response: String = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: text/plain\r\n\r\nOK") throws {
        self.path = path
        self.response = response
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        unlink(path)
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let listening = descriptor
        let response = response
        Thread.detachNewThread {
            while true {
                let client = accept(listening, nil, nil)
                if client < 0 { return }
                var buffer = [UInt8](repeating: 0, count: 1024)
                _ = recv(client, &buffer, buffer.count, 0)
                let bytes = Array(response.utf8)
                _ = send(client, bytes, bytes.count, 0)
                close(client)
            }
        }
    }

    func stop() {
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
        unlink(path)
    }

    deinit { stop() }
}

final class Holder: @unchecked Sendable {
    nonisolated(unsafe) var socket: FakeDockerSocket?
}

/// Collects what a run is shown.
final class Console: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func add(_ more: String) { lock.lock(); text += more; lock.unlock() }
    var value: String { lock.lock(); defer { lock.unlock() }; return text }
}

/// A fake `colima` in a folder of its own: it logs how it was called, and does what a test's script says.
final class FakeColima: @unchecked Sendable {
    let folder: URL
    var program: String { folder.appending(path: "colima").path(percentEncoded: false) }
    var log: URL { folder.appending(path: "calls.log") }
    /// The marker of the engine being up, which the tests' ping looks for.
    var up: String { folder.appending(path: "up").path(percentEncoded: false) }

    init(_ script: String) throws {
        folder = URL(filePath: "/tmp/ais-colima-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let body = "#!/bin/sh\necho \"$COLIMA_HOME|$*\" >> '\(log.path)'\n" + script.replacingOccurrences(of: "$UP", with: "'\(up)'") + "\n"
        try body.write(to: folder.appending(path: "colima"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var calls: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var pings: @Sendable (String) async -> Bool {
        let up = up
        return { _ in FileManager.default.fileExists(atPath: up) }
    }
}

@Suite(.serialized) struct ColimaEnginesTests {
    let target = ColimaTarget(home: URL(filePath: "/tmp/ais-home/.colima", directoryHint: .isDirectory), profile: "default")

    func engines(_ colima: FakeColima?, ping: (@Sendable (String) async -> Bool)? = nil, timeout: Duration = .seconds(20)) -> ColimaEngines {
        let answer: @Sendable (String) async -> Bool = ping ?? colima?.pings ?? { @Sendable _ in false }
        return ColimaEngines(locate: { [program = colima?.program] in program }, ping: answer,
                             timeout: timeout, pollInterval: .milliseconds(20), path: "/usr/bin:/bin")
    }

    @Test func anEngineThatAnswersIsLeftAlone() async throws {
        let colima = try FakeColima("touch $UP")
        let console = Console()
        let outcome = await engines(colima, ping: { _ in true }).ensure(target, output: console.add)
        #expect(outcome == .alreadyUp)
        #expect(colima.calls.isEmpty)
        #expect(console.value.isEmpty)
    }

    @Test func aStoppedEngineIsStartedAndWaitedFor() async throws {
        let colima = try FakeColima("echo 'starting colima'; sleep 0.2; echo 'done'; touch $UP")
        let console = Console()
        let outcome = await engines(colima).ensure(target, output: console.add)
        #expect(outcome == .started)
        // Only `colima start --profile <profile>`, in Colima's home of the target.
        #expect(colima.calls == ["/tmp/ais-home/.colima|start --profile default"])
        #expect(console.value.contains("starting colima"))
        #expect(console.value.contains("done"))
        #expect(FileManager.default.fileExists(atPath: colima.up))
    }

    @Test func itWaitsForTheEnginesAnswerNotForColimasExit() async throws {
        // colima returns at once; the engine answers 0.4 s later.
        let colima = try FakeColima("echo started; (sleep 0.4; touch $UP) >/dev/null 2>&1 &")
        let started = ContinuousClock.now
        let outcome = await engines(colima).ensure(target)
        #expect(outcome == .started)
        #expect(ContinuousClock.now - started >= .milliseconds(350))
        #expect(FileManager.default.fileExists(atPath: colima.up))
    }

    @Test func withTheRealPingItWaitsForTheSocketToAnswer() async throws {
        let home = FakeHome()
        let socket = home.colimaSocket("default")
        let colima = try FakeColima("sleep 0.1")
        let engines = ColimaEngines(locate: { [program = colima.program] in program }, timeout: .seconds(20), pollInterval: .milliseconds(20), path: "/usr/bin:/bin")
        let real = home.target("default")
        let server = Holder()
        let answering = Task {
            try? await Task.sleep(for: .milliseconds(500))
            server.socket = try? FakeDockerSocket(path: socket)
        }
        let started = ContinuousClock.now
        let outcome = await engines.ensure(real)
        answering.cancel()
        #expect(outcome == .started)
        #expect(ContinuousClock.now - started >= .milliseconds(450))
        server.socket?.stop()
    }

    @Test func severalRunsShareOneStart() async throws {
        let colima = try FakeColima("echo 'one'; sleep 0.5; touch $UP")
        let engines = engines(colima)
        let consoles = (0..<5).map { _ in Console() }
        let outcomes = await withTaskGroup(of: ColimaEngines.Outcome.self) { group in
            for (index, console) in consoles.enumerated() {
                group.addTask {
                    // The last joins when the start is under way, after colima printed.
                    if index == 4 { try? await Task.sleep(for: .milliseconds(250)) }
                    return await engines.ensure(self.target, output: console.add)
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outcomes.allSatisfy { $0 == .started })
        #expect(colima.calls.count == 1)
        // Each run was shown what colima said, the late one too.
        for console in consoles { #expect(console.value.contains("one")) }
        #expect(await engines.running == 0)
    }

    @Test func differentProfilesStartApartAndTogether() async throws {
        let colima = try FakeColima("sleep 0.3; touch \"$COLIMA_HOME/$(echo \"$*\" | sed 's/.*--profile //').up\"")
        let home = FakeHome()
        let colimaHome = home.folder(".colima")
        let a = ColimaTarget(home: colimaHome, profile: "a")
        let b = ColimaTarget(home: colimaHome, profile: "b")
        let engines = ColimaEngines(
            locate: { [program = colima.program] in program },
            ping: { path in FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent + ".up") },
            timeout: .seconds(20), pollInterval: .milliseconds(20), path: "/usr/bin:/bin")
        let started = ContinuousClock.now
        async let first = engines.ensure(a)
        async let second = engines.ensure(b)
        let outcomes = await [first, second]
        #expect(outcomes == [.started, .started])
        #expect(colima.calls.sorted().map { $0.split(separator: "|").last.map(String.init) ?? "" } == ["start --profile a", "start --profile b"])
        // Together, not one after the other.
        #expect(ContinuousClock.now - started < .milliseconds(1500))
    }

    @Test func aRunAfterTheStartFindsItUpAndStartsNothing() async throws {
        let colima = try FakeColima("touch $UP")
        let engines = engines(colima)
        #expect(await engines.ensure(target) == .started)
        #expect(await engines.ensure(target) == .alreadyUp)
        #expect(colima.calls.count == 1)
    }

    @Test func aStartThatFailsSaysWhy() async throws {
        let colima = try FakeColima("echo 'preparing'; echo 'FATA[0001] error starting vm: boom' >&2; exit 1")
        let console = Console()
        let outcome = await engines(colima).ensure(target, output: console.add)
        #expect(outcome == .failed("FATA[0001] error starting vm: boom"))
        #expect(console.value.contains("preparing"))
        let engines = engines(colima)
        // A failure isn't kept: the next run tries again.
        #expect(await engines.ensure(target) == .failed("FATA[0001] error starting vm: boom"))
        #expect(colima.calls.count == 2)
    }

    @Test func aStartThatFailsWhileTheEngineIsUpAnyway() async throws {
        // Another start brought it up meanwhile.
        let colima = try FakeColima("touch $UP; exit 1")
        #expect(await engines(colima).ensure(target) == .started)
    }

    @Test func withoutColimaNothingIsStarted() async {
        let outcome = await ColimaEngines(locate: { nil }, ping: { _ in false }, timeout: .seconds(1), pollInterval: .milliseconds(20)).ensure(target)
        #expect(outcome == .notInstalled)
    }

    @Test func anEngineThatNeverAnswersTimesOut() async throws {
        let colima = try FakeColima("echo started")
        let engines = engines(colima, timeout: .milliseconds(400))
        let started = ContinuousClock.now
        #expect(await engines.ensure(target) == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(5))
        // On a busy machine even the stub process may outlive the 400 ms caller deadline.
        while await engines.running != 0, ContinuousClock.now - started < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await engines.running == 0)
    }

    @Test func aRunGivesUpAtTheTimeoutButColimaGoesOnToItsEnd() async throws {
        let colima = try FakeColima("sleep 2; touch $UP")
        let engines = engines(colima, timeout: .milliseconds(400))
        let started = ContinuousClock.now
        #expect(await engines.ensure(target) == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(2))
        // Not killed half way: still starting, for the Containers page to wait for, then up.
        #expect(await engines.isStarting(profile: target.profile))
        let retry = ContinuousClock.now
        #expect(await engines.ensure(target) == .timedOut)
        #expect(ContinuousClock.now - retry < .seconds(1))
        #expect(colima.calls.count == 1)
        try await Task.sleep(for: .milliseconds(2500))
        #expect(FileManager.default.fileExists(atPath: colima.up))
        #expect(await engines.running == 0)
    }

    @Test func stoppingTheWaitEndsItAtOnceAndLeavesTheStartRunning() async throws {
        let colima = try FakeColima("sleep 1; touch $UP")
        let engines = engines(colima)
        let waiting = Task { await engines.ensure(target) }
        try await Task.sleep(for: .milliseconds(300))
        let cancelled = ContinuousClock.now
        waiting.cancel()
        #expect(await waiting.value == .cancelled)
        #expect(ContinuousClock.now - cancelled < .milliseconds(500))
        // Colima isn't killed half way: it finishes, and a run asking after finds the engine up.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(FileManager.default.fileExists(atPath: colima.up))
        #expect(await engines.running == 0)
        #expect(await engines.ensure(target) == .alreadyUp)
        #expect(colima.calls.count == 1)
    }

    @Test func stoppingOneOfSeveralWaitsLeavesTheOthersWaiting() async throws {
        let colima = try FakeColima("sleep 0.6; touch $UP")
        let engines = engines(colima)
        let first = Task { await engines.ensure(target) }
        let second = Task { await engines.ensure(target) }
        try await Task.sleep(for: .milliseconds(200))
        first.cancel()
        #expect(await first.value == .cancelled)
        #expect(await second.value == .started)
        #expect(colima.calls.count == 1)
    }

    @Test func stoppingBeforeItBeginsStartsNothing() async throws {
        let colima = try FakeColima("touch $UP")
        let engines = engines(colima)
        let waiting = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await engines.ensure(target)
        }
        #expect(await waiting.value == .cancelled)
        #expect(colima.calls.isEmpty)
    }

    @Test func stoppingWhileTheEngineIsAwaitedEndsThePolling() async throws {
        actor Probe {
            private(set) var count = 0
            func ping() -> Bool {
                count += 1
                return false
            }
        }
        let probe = Probe()
        let colima = try FakeColima("echo started")
        let engines = engines(colima, ping: { _ in await probe.ping() })
        let waiting = Task { await engines.ensure(target) }
        defer { waiting.cancel() }
        // The first ping precedes launch. Only the second proves that polling has begun.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await probe.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await probe.count >= 2)
        waiting.cancel()
        #expect(await waiting.value == .cancelled)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await engines.running == 0)
    }
}

@Suite struct DockerPingTests {
    @Test func anEngineThatSaysOKAnswers() async throws {
        let home = FakeHome()
        let server = try FakeDockerSocket(path: home.colimaSocket("default"))
        #expect(await DockerPing.answers(at: server.path))
        server.stop()
        #expect(await DockerPing.answers(at: server.path) == false)
    }

    @Test func aMissingSocketOrAStaleOneDoesNot() async throws {
        let home = FakeHome()
        #expect(await DockerPing.answers(at: home.colimaSocket("none")) == false)
        // A file that is no socket.
        home.write("", to: ".colima/stale/docker.sock")
        #expect(await DockerPing.answers(at: home.colimaSocket("stale")) == false)
    }

    @Test func aServerThatAnswersAnotherThingDoesNot() async throws {
        let home = FakeHome()
        let server = try FakeDockerSocket(path: home.colimaSocket("a"), response: "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\n\r\nOK")
        #expect(await DockerPing.answers(at: server.path) == false)
        let other = try FakeDockerSocket(path: home.colimaSocket("b"), response: "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nnope")
        #expect(await DockerPing.answers(at: other.path) == false)
    }

    @Test func aPathThatDoesntFitASocketAddressIsNoEngine() async {
        #expect(await DockerPing.answers(at: "/tmp/" + String(repeating: "a", count: 120) + "/docker.sock") == false)
    }
}

@Suite struct ColimaCLITests {
    @Test func colimaIsFoundInThePathsFolders() throws {
        let colima = try FakeColima("true")
        #expect(ColimaCLI.locate(in: "/nonexistent:\(colima.folder.path)") == colima.program)
        #expect(ColimaCLI.locate(in: "/nonexistent") == nil)
    }

    @Test func aProfileIsTheFolderOfAColimaSocket() {
        #expect(ColimaCLI.profile(ofSocket: URL(filePath: "/Users/a/.colima/dev/docker.sock")) == "dev")
        #expect(ColimaCLI.profile(ofSocket: URL(filePath: "/var/run/docker.sock")) == nil)
    }
}
