import Foundation
import Store
import Testing

@Suite struct FeedItemTests {
    @Test func historySurvivesRemovalAndUsesCompletionDate() {
        let run = AutomationRun(automationID: UUID(), outcome: .failed, reason: "Scheduled", error: "Missing file")
        var job = ServerJob(id: run.id, name: "Deploy", projectID: nil, server: "staging", folder: "/tmp",
                            runAt: run.startedAt.addingTimeInterval(-60), deploy: "true")
        job.finishedAt = run.startedAt.addingTimeInterval(60)
        func items(_ query: String) -> [FeedItem.ID] {
            FeedItem.merged(runs: [run], jobs: [job], scenarios: [], query: query).map(\.id)
        }
        #expect(items("") == [.job(job.id), .run(run.id)])
        #expect(items(" STAGING ") == [.job(job.id)])
        #expect(items("missing") == [.run(run.id)])
        #expect(items("unrelated").isEmpty)
    }
}

@Test func approvalAndFailureFiltersDoNotMixSources() {
    let ok = AutomationRun(automationID: UUID(), outcome: .started, reason: "Manual")
    let failed = AutomationRun(automationID: UUID(), outcome: .failed, reason: "Scheduled")
    var job = ServerJob(name: "Release", projectID: nil, server: "demo", folder: "/tmp", runAt: .distantPast, deploy: "true")
    job.startedAt = failed.startedAt.addingTimeInterval(60)
    job.state = "rollbackFailed"
    func items(_ filter: FeedItem.Filter, _ query: String = "") -> [FeedItem.ID] {
        FeedItem.merged(runs: [ok, failed], jobs: [job], scenarios: [], query: query, filter: filter).map(\.id)
    }
    #expect(items(.requests).isEmpty)
    #expect(FeedItem.Filter.requests.showsRequests)
    #expect(!FeedItem.Filter.errors.showsRequests)
    #expect(items(.errors) == [.job(job.id), .run(failed.id)])
    #expect(items(.errors, "scheduled") == [.run(failed.id)])
    #expect(items(.jobs) == [.job(job.id)])
    #expect(items(.automations).count == 2)
    job.state = "succeeded"
    #expect(items(.errors) == [.run(failed.id)])
    job.problem = "Offline"
    #expect(items(.errors, "offline") == [.job(job.id)])
}
