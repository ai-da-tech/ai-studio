import Foundation
import Running
import Testing

@Test func runHistoryKeepsIndependentFailuresAndRestoresInterruptedStarts() throws {
    var history = RunHistory()
    let a = history.begin(configuration: "a", title: "Test")
    history.finish(a, result: .exited(1))
    history.finish(a, result: .stopped)
    _ = history.begin(configuration: "b", title: "Other")
    let next = history.begin(configuration: "a", title: "Test")
    history.finish(next, result: .exited(0))
    var restored = try JSONDecoder().decode(RunHistory.self, from: JSONEncoder().encode(history))
    restored.recover()
    #expect(restored.items.map(\.result) == [.exited(0), .interrupted, .exited(1)])
    #expect(restored.recoveredAfterFailure(restored.items[0]))
}
