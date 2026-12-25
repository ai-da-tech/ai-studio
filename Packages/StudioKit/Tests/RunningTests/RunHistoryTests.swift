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

@Test func historyFiltersRecognizeRecoveryAcrossStoppedRuns() {
    var history = RunHistory()
    let failure = history.begin(configuration: "a", title: "Test Suite")
    history.finish(failure, result: .failed)
    let stop = history.begin(configuration: "a", title: "Test Suite")
    history.finish(stop, result: .stopped)
    let success = history.begin(configuration: "a", title: "Test Suite")
    history.finish(success, result: .exited(0))
    _ = history.begin(configuration: "b", title: "Build")
    history.recover()
    #expect(history.matching(.failures, query: " suite ").map(\.id) == [failure])
    #expect(history.matching(.failures, query: "").count == 2)
    #expect(history.matching(.recovered, query: "TEST").map(\.id) == [success])
    #expect(history.matching(.all, query: "").count == 4)
}
