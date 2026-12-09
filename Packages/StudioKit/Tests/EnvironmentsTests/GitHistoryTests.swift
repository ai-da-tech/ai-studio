import Foundation
import Testing
@testable import Environments

struct GitHistoryTests {
    /// A real repository: a file written, changed, then renamed and changed again.
    @Test func aFilesHistoryAcrossARename() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let setup = try await host.run("""
            git init -q && git config user.email t@example.com && git config user.name Tess && \
            mkdir -p src && printf 'one\\n' > src/old.txt && git add . && git commit -qm 'Add the file' && \
            printf 'one\\ntwo\\n' > src/old.txt && git commit -qam 'Add a line' && \
            git mv src/old.txt src/new.txt && printf 'one\\ntwo\\nthree\\n' > src/new.txt && git add . && git commit -qm 'Rename and grow'
            """, in: root.path(percentEncoded: false), timeout: .seconds(120))
        #expect(setup.status == 0, "\(setup.output)")

        let place = try await GitHistory.place(of: root.appending(path: "src/new.txt").path(percentEncoded: false), on: host)
        #expect(place.path == "src/new.txt")
        let commits = try await GitHistory.log(of: place, on: host)
        #expect(commits.map(\.subject) == ["Rename and grow", "Add a line", "Add the file"])
        #expect(commits.map(\.path) == ["src/new.txt", "src/old.txt", "src/old.txt"])
        #expect(commits[0].author == "Tess" && commits[0].date != nil && commits[0].short.count >= 7)

        let diff = try await GitHistory.diff(of: commits[1], in: place, on: host)
        #expect(diff.lines.filter { $0.kind == .added }.map(\.text) == ["two"])
        #expect(try await GitHistory.contents(at: commits[2], in: place, on: host) == "one\n")

        // Back to before the rename: the old contents at today's path.
        try await GitHistory.restore(commits[1], in: place, on: host)
        #expect(try String(contentsOf: root.appending(path: "src/new.txt"), encoding: .utf8) == "one\ntwo\n")
    }
}
