import Foundation
import Testing
@testable import Environments

@Test(.timeLimit(.minutes(1))) func shortCommandsDeliverAllOutputBeforeExit() async {
    await withTaskGroup(of: Void.self) { group in
        for worker in 0..<4 {
            group.addTask {
                for round in 0..<25 {
                    let expected = "done-\(worker)-\(round)-готово"
                    let command = RunningCommand(executable: "/usr/bin/printf", arguments: ["%s", expected])
                    var text = ""
                    var exit: Int32?
                    for await event in command.events {
                        #expect(exit == nil)
                        switch event {
                        case .output(let chunk): text += chunk
                        case .exited(let code):
                            #expect(text == expected)
                            exit = code
                        case .failed(let reason): Issue.record("Command failed: \(reason)")
                        }
                    }
                    #expect(exit == 0)
                }
            }
        }
    }
}

@Test func commandOutputPreservesLineEndingsAcrossReads() {
    let bytes = Data("готово\r\nnext\rprogress\r".utf8)
    for split in 0...bytes.count {
        var decoder = OutputDecoder()
        let first = decoder.decode(bytes.prefix(split)) ?? ""
        let second = decoder.decode(bytes.suffix(from: split)) ?? ""
        let tail = decoder.decode(Data(), final: true) ?? ""
        #expect(first + second + tail == "готово\nnext\rprogress\r")
    }
}
