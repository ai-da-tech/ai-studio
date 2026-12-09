import Foundation
import Testing
@testable import Environments

@Suite struct GitAnnotateTests {
    private func repository() async throws -> (GitRepository, URL, (String) async throws -> String) {
        let root = FileManager.default.temporaryDirectory.appending(path: "gitblame-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let folder = root.path(percentEncoded: false)
        let sh: (String) async throws -> String = { command in
            try await host.run(command, in: folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q -b main && git config commit.gpgsign false")
        return (GitRepository(root: folder, host: host), root, sh)
    }

    @Test func blameNamesWhoChangedEachLineAcrossARename() async throws {
        let (git, root, sh) = try await repository()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await sh("printf 'one\\ntwo\\nthree\\n' > a.txt && git add -A && GIT_AUTHOR_NAME=Ann GIT_AUTHOR_EMAIL=a@x GIT_COMMITTER_NAME=Ann GIT_COMMITTER_EMAIL=a@x GIT_AUTHOR_DATE=1700000000 git commit -qm first")
        _ = try await sh("git mv a.txt b.txt && printf 'one\\nTWO\\nthree\\n' > b.txt && git add -A && GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@x GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@x git commit -qm second")
        _ = try await sh("printf 'one\\nTWO\\nthree\\nfour\\n' > b.txt")
        let lines = try await git.blame("b.txt")
        #expect(lines.map(\.text) == ["one", "TWO", "three", "four"])
        #expect(lines.map(\.number) == [1, 2, 3, 4])
        #expect(lines.map(\.author) == ["Ann", "Bob", "Ann", "Not Committed Yet"])
        #expect(lines[0].path == "a.txt" && lines[1].path == "b.txt" && lines[0].summary == "first")
        #expect(lines[0].date == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(lines[3].isUncommitted && !lines[0].isUncommitted)
        #expect(lines[0].commit.path == "a.txt" && lines[0].commit.short == lines[0].short)
    }

    @Test func aLogLongerThanTheHostKeepsIsReadWhole() async throws {
        let (git, root, sh) = try await repository()
        defer { try? FileManager.default.removeItem(at: root) }
        // 1200 commits with long subjects: well over the 100 000 characters a command's output is cut to.
        var stream = ""
        for number in 1...1200 {
            let message = "Commit number \(number) " + String(repeating: "x", count: 100)
            stream += "commit refs/heads/main\ncommitter T <t@t> \(1_700_000_000 + number) +0000\ndata \(message.utf8.count)\n\(message)\n"
            stream += "\n"
        }
        try stream.write(to: root.appending(path: "stream"), atomically: true, encoding: .utf8)
        _ = try await sh("git fast-import --quiet < stream && git checkout -q main")
        let log = try await git.log(.current, limit: 1500)
        #expect(log.count == 1200)
        #expect(log.first?.subject.hasPrefix("Commit number 1200 ") == true && log.last?.subject.hasPrefix("Commit number 1 ") == true)
        #expect(GitGraphRow.layout(log).allSatisfy { $0.column == 0 })
    }
}
