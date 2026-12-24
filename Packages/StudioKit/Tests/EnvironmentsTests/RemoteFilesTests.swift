import Foundation
import Testing
@testable import Environments

@Test func listingsReadAsFindAndStatWriteThem() {
    let entries = RemoteListing.parse("""
    f|f|120|1765000000.5|-rw-r--r--|deploy|app.log
    d|l|7|1765000000|lrwxrwxrwx|root|current
    d|d|4096|1764000000|drwxr-xr-x|deploy|releases
    f|f|3|1764000000|-rw-r--r--|deploy|a|b.txt
    """)
    #expect(entries.map(\.name) == ["current", "releases", "app.log", "a|b.txt"])
    #expect(entries[0].isFolder && entries[0].isLink)
    #expect(entries[2].size == 120 && entries[2].owner == "deploy" && entries[2].modified == Date(timeIntervalSince1970: 1765000000.5))
}

@Test func processesReadAsPsWritesThem() {
    let processes = RemoteListing.parseProcesses("""
        1     0 root      0.0  0.1  11232    12-03:04:05 /sbin/init splash
      812     1 www-data  2.5  1.3 104520       03:12 nginx: worker process
    """)
    #expect(processes.map(\.pid) == [1, 812])
    #expect(processes[1].user == "www-data" && processes[1].cpu == 2.5 && processes[1].resident == 104520)
    #expect(processes[1].command == "nginx: worker process" && processes[0].elapsed == "12-03:04:05")
}

@Test func processTableSearchAndOrdering() async {
    let rows = RemoteListing.parseProcesses("""
        1 0 root 0.1 0.2 1200 01:11 /sbin/init
        2 1 deploy 2.0 0.1 1200 00:11 worker --queue
        3 1 deploy 3.0 0.2 1800 00:12 worker --web
    """)
    let cpu = [KeyPathComparator(\RemoteProcess.cpu, order: .reverse)]
    #expect(await RemoteProcess.rows(rows, search: "   ", order: cpu).map(\.pid) == [3, 2, 1])
    #expect(await RemoteProcess.rows(rows, search: "DEPLOY\tqueue 2", order: cpu).map(\.pid) == [2])
    #expect(await RemoteProcess.rows(rows, search: "root web", order: cpu).isEmpty)
    #expect(await RemoteProcess.rows(rows, search: "worker", order: [KeyPathComparator(\.pid)]).map(\.pid) == [2, 3])
}

@Test func deletingTheRootTopFoldersOrHomeIsRefused() {
    for path in ["/", "/etc", "/home/deploy", "/home", "/var/../etc/x", "relative"] {
        #expect(!RemoteListing.mayRemove(path, home: "/home/deploy"), "\(path)")
    }
    #expect(RemoteListing.mayRemove("/home/deploy/tmp", home: "/home/deploy"))
    #expect(RemoteListing.mayRemove("/var/log/app", home: "/home/deploy"))
}

@Test func thisMacListsAFolderWithStat() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ais-files-\(UUID().uuidString.prefix(6))")
    try FileManager.default.createDirectory(at: folder.appending(path: "inner"), withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: folder.appending(path: "a file.txt"))
    try Data().write(to: folder.appending(path: ".hidden"))
    defer { try? FileManager.default.removeItem(at: folder) }
    let host = LocalHost()
    let entries = try await host.entries(in: folder.path)
    #expect(entries.map(\.name) == ["inner", ".hidden", "a file.txt"])
    #expect(entries[2].size == 5 && entries[0].isFolder)
    try await host.makeFolder(folder.appending(path: "made").path)
    try await host.move(folder.appending(path: "made").path, to: folder.appending(path: "moved").path)
    try await host.remove(folder.appending(path: "moved").path, home: NSHomeDirectory())
    #expect(try await host.entries(in: folder.path).count == 3)
    #expect(try await host.processes().contains { $0.pid == Int(ProcessInfo.processInfo.processIdentifier) })
}
