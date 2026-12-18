import Running
import Testing

@MainActor
@Test func stoppingDuringPreparationDiscardsLateCompletion() async {
    var resume: CheckedContinuation<String, Never>?
    var launched = false
    let preparation = RunPreparation.start {
        await withCheckedContinuation { resume = $0 }
    } completion: { _ in launched = true }
    while resume == nil { await Task.yield() }
    preparation.cancel()
    resume?.resume(returning: "late")
    await preparation.value
    #expect(!launched)

    let retry = RunPreparation.start { "ready" } completion: { result in
        launched = (try? result.get()) == "ready"
    }
    await retry.value
    #expect(launched)
}
